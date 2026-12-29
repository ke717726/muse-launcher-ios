// FeatureSystem.swift — cold-start snapshot, rule lists, request governor, App Intents, share inbox.

import AppIntents
import CryptoKit
import Foundation
import ImageIO
import Network
import SwiftUI
import UIKit
import WebKit

// MARK: - Feature localisation

/// Thin wrapper over the central L10n table; the former
/// in-file duplicate table was removed in 1.5.7 (50).
enum FeatureL10n {
    static func text(_ key: String, language: LanguageMode) -> String {
        L10n.text(key, language: language)
    }
}

/// Feature toggles persisted in UserDefaults. Domain lock defaults
/// OFF: a strict muse.ai-only lock also blocks the Meta / Google /
/// Apple sign-in pages URLPolicy deliberately keeps in-app, so it
/// must be an explicit opt-in. Tracker blocking defaults ON: it only
/// touches third-party subresources from known tracking domains.
enum FeatureFlags {
    private static let domainLockKey = "feature.domainLock.enabled.v1"
    private static let trackerBlockingKey = "feature.trackerBlocking.enabled.v1"

    static var domainLockEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: domainLockKey) }
        set { UserDefaults.standard.set(newValue, forKey: domainLockKey) }
    }

    static var trackerBlockingEnabled: Bool {
        get {
            // object(forKey:) distinguishes "never set" (default on)
            // from an explicit off.
            guard let value = UserDefaults.standard.object(
                forKey: trackerBlockingKey
            ) as? Bool else { return true }
            return value
        }
        set { UserDefaults.standard.set(newValue, forKey: trackerBlockingKey) }
    }
}

// MARK: - B1 Cold-start cache: account-list snapshot

/// Minimal, render-ready copy of the account list for the first
/// frame after a cold start, before AccountStore has parsed
/// accounts.json and rebuilt its state. Also the data source for
/// the C5 App Intent entity query, which runs without the app's
/// stores.
///
/// Privacy: entries carry `Account.shareableName`, never the
/// detected email/phone identity (same rule Account documents for
/// snapshots). The real display name replaces it as soon as
/// AccountStore loads, a frame or two later.
struct AccountListSnapshot: Codable, Equatable {
    struct Entry: Codable, Equatable, Identifiable {
        var id: UUID
        var name: String
        var avatarText: String
        var avatarImageFileName: String?
        var colorHex: String
        var tags: [String]

        /// Letter-tile text, mirroring Account.avatarDisplayText.
        var avatarDisplayText: String {
            let custom = avatarText.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !custom.isEmpty {
                return String(custom.prefix(2))
            }
            guard let first = name.first(
                where: { $0.isLetter || $0.isNumber }
            ) else {
                return "m"
            }
            return String(first).uppercased()
        }

        var color: Color { Color(hex: colorHex) }
    }

    static let currentVersion = 1
    /// Matches AccountStore's stored-account cap.
    static let maxEntries = AccountLimits.maxStoredAccounts

    var version: Int
    var savedAtEpoch: Double
    var selectedAccountID: UUID?
    var entries: [Entry]

    init(accounts: [Account], selectedAccountID: UUID?) {
        version = Self.currentVersion
        savedAtEpoch = Date().timeIntervalSince1970
        self.selectedAccountID = selectedAccountID
        entries = accounts.prefix(Self.maxEntries).map { account in
            Entry(
                id: account.id,
                name: String(account.shareableName.prefix(64)),
                avatarText: String(account.avatarText.prefix(8)),
                avatarImageFileName: account.avatarImageFileName.map {
                    ($0 as NSString).lastPathComponent
                },
                colorHex: account.colorHex,
                tags: Array(account.tags.prefix(20).map {
                    String($0.prefix(32))
                })
            )
        }
    }
}

/// Snapshot persistence: one small JSON file under
/// Application Support/FeatureCache, written atomically. Load is
/// synchronous and bounded (<= 512 KB) so it is safe on the
/// cold-start path and inside an App Intent query.
enum ColdStartCache {
    private static let maxSnapshotBytes = 512 * 1024
    /// Serial write queue + latest-generation fence
    /// (P2-10): concurrent detached saves used to race
    /// their atomic writes, so an older snapshot could
    /// land last. Writes now run one at a time and a
    /// save whose generation is no longer the latest
    /// seen is dropped inside the queue.
    private static let saveQueue = DispatchQueue(
        label: "ml.coldstart.save"
    )
    nonisolated(unsafe) private static var latestGeneration = 0

    static var cacheDirectory: URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return support.appendingPathComponent(
            "FeatureCache", isDirectory: true
        )
    }

    static var snapshotURL: URL? {
        cacheDirectory?.appendingPathComponent("account-snapshot.json")
    }

    /// Same directory AccountStore keeps avatar files in.
    static var avatarsDirectory: URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return support.appendingPathComponent("Avatars", isDirectory: true)
    }

    /// Persist a snapshot built by the caller (AccountStore
    /// builds it off the main actor). Encoding a few hundred
    /// small entries is sub-ms to a few ms, and the write is
    /// atomic (tmp + rename via .atomic).
    @discardableResult
    static func save(
        snapshot: AccountListSnapshot, generation: Int = 0
    ) -> Bool {
        saveQueue.sync {
            if generation > 0 {
                guard generation >= latestGeneration else {
                    return false
                }
                latestGeneration = generation
            }
            guard let directory = cacheDirectory,
                  let url = snapshotURL else {
                return false
            }
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(snapshot)
                guard data.count <= maxSnapshotBytes else {
                    return false
                }
                try data.write(to: url, options: [.atomic])
                return true
            } catch {
                return false
            }
        }
    }

    /// Synchronous load for first-frame rendering. Any problem
    /// (missing, oversized, corrupt, future version) yields nil and
    /// the caller falls back to the normal empty/loading UI.
    static func load() -> AccountListSnapshot? {
        guard let url = snapshotURL,
              let attributes = try? FileManager.default
                  .attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0, size <= maxSnapshotBytes,
              let data = try? Data(contentsOf: url),
              data.count <= maxSnapshotBytes,
              let snapshot = try? JSONDecoder().decode(
                  AccountListSnapshot.self, from: data
              ),
              snapshot.version == AccountListSnapshot.currentVersion
        else { return nil }
        // Dedupe by id on load: a damaged/hand-edited snapshot
        // with repeated ids must not trap downstream
        // Dictionary(uniqueKeysWithValues:) builders or render
        // duplicate tiles. First occurrence wins (list order).
        var seenIDs = Set<UUID>()
        let deduped = snapshot.entries.filter {
            seenIDs.insert($0.id).inserted
        }
        return AccountListSnapshot(
            version: snapshot.version,
            savedAtEpoch: snapshot.savedAtEpoch,
            selectedAccountID: snapshot.selectedAccountID,
            entries: Array(deduped.prefix(
                AccountListSnapshot.maxEntries
            ))
        )
    }

}

extension AccountListSnapshot {
    init(
        version: Int, savedAtEpoch: Double,
        selectedAccountID: UUID?, entries: [Entry]
    ) {
        self.version = version
        self.savedAtEpoch = savedAtEpoch
        self.selectedAccountID = selectedAccountID
        self.entries = entries
    }
}

// MARK: - Cold-start DNS/TLS preconnect (1.5.7 (55))

/// One-shot DNS + TCP + TLS warm-up for the host the first
/// page needs, fired from App init in parallel with store load
/// and first web-view creation. NWConnection with .tls resolves
/// the host through the system resolver and completes the TLS
/// handshake (SNI only: no HTTP request, no cookies, no account
/// data), then cancels immediately.
///
/// Honest scope: WKWebView runs in the WebContent process with
/// its own connection pool, so this does NOT hand the page a
/// ready socket. What it warms is the system DNS cache and the
/// network route/radio, which the WebContent process then hits
/// warm instead of paying a cold resolver round trip inside the
/// first navigation. No static-resource prefetch: muse.ai is a
/// dynamic app and prefetched bundles risk serving stale code.
///
/// Cost: one short TLS handshake once per cold start, utility
/// queue, 4s hard timeout, nothing retained after ready/fail.
/// Skipped in Low Power Mode, where the extra radio wake is
/// exactly what the mode exists to avoid.
@MainActor
enum ColdStartPreconnect {
    /// One-shot constrained-path (Low Data Mode) check for
    /// optional work such as account prewarm (68 audit P2).
    /// Unknown/timeout counts as constrained: optional work
    /// fails closed.
    static func isConstrainedPath() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            var resumed = false
            func finish(_ value: Bool) {
                guard !resumed else { return }
                resumed = true
                // Break monitor -> handler -> finish -> monitor
                // retain cycle; cancel() alone keeps the handler.
                monitor.pathUpdateHandler = nil
                monitor.cancel()
                continuation.resume(returning: value)
            }
            monitor.pathUpdateHandler = { path in
                DispatchQueue.main.async {
                    finish(path.isConstrained)
                }
            }
            monitor.start(queue: DispatchQueue.global(
                qos: .utility
            ))
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 1
            ) { finish(true) }
        }
    }

    private static var didRun = false
    private static var inFlight: [NWConnection] = []

    static func runOnce() {
        guard !didRun,
              !ProcessInfo.processInfo.isLowPowerModeEnabled
        else { return }
        didRun = true
        for host in ["muse.ai"] {
            let parameters = NWParameters.tls
            // Cellular (expensive) paths are allowed (67):
            // the warm-up is one SNI handshake with no HTTP
            // payload, and skipping it on cellular left the
            // first navigation/download paying the cold DNS +
            // radio wake-up that read as "downloads only work
            // on Wi-Fi". Low Data Mode (constrained) is still
            // respected: the user explicitly asked the system
            // to defer optional traffic there.
            parameters.prohibitConstrainedPaths = true
            let connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: 443,
                using: parameters
            )
            inFlight.append(connection)
            // Weak capture + handler cleared on terminal
            // state: a strong capture would let the
            // connection retain itself through its own
            // handler for the process lifetime.
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .ready, .failed, .cancelled:
                    connection?.stateUpdateHandler = nil
                    connection?.cancel()
                    Task { @MainActor in
                        inFlight.removeAll { $0 === connection }
                    }
                default:
                    break
                }
            }
            connection.start(
                queue: DispatchQueue.global(qos: .utility)
            )
            // Hard stop: a hung handshake must never keep the
            // radio (or this process) awake past cold start.
            DispatchQueue.global(qos: .utility)
                .asyncAfter(deadline: .now() + 4) {
                    connection.cancel()
                }
        }
    }
}

// MARK: - B1 Avatar ImageIO pre-decode

/// ImageIO thumbnail decoding for avatar files, mirroring the caps
/// AccountStore applies (5 MB file, 4096 px declared dimension) so a
/// replaced/corrupt avatar can never turn cold start into a
/// decompression-bomb decode. `kCGImageSourceShouldCacheImmediately`
/// forces the bitmap decode here, off the render path, instead of
/// lazily on first draw.
enum AvatarImagePredecoder {
    static let defaultMaxPixelSize = 192
    static let maxFileBytes = 5 * 1024 * 1024
    static let maxDeclaredPixels = 4096

    /// Decode image data downsampled so its longest side is at most
    /// `maxPixelSize` (192 covers the largest 64 pt tile at 3x).
    /// Returns nil for oversized-dimension or undecodable data; the
    /// caller shows the letter tile, exactly like AccountStore.
    static func decode(
        data: Data, maxPixelSize: Int = defaultMaxPixelSize,
        maxFileBytes: Int = AvatarImagePredecoder.maxFileBytes,
        maxDeclaredPixels: Int = AvatarImagePredecoder
            .maxDeclaredPixels
    ) -> UIImage? {
        guard !data.isEmpty, data.count <= maxFileBytes,
              maxPixelSize > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        if let properties = CGImageSourceCopyPropertiesAtIndex(
               source, 0, nil
           ) as? [String: Any],
           let width = (properties[kCGImagePropertyPixelWidth as String]
               as? NSNumber)?.intValue,
           let height = (properties[kCGImagePropertyPixelHeight as String]
               as? NSNumber)?.intValue {
            guard width > 0, height > 0,
                  width <= maxDeclaredPixels,
                  height <= maxDeclaredPixels else { return nil }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary
        ) else { return nil }
        return UIImage(cgImage: thumbnail, scale: 3, orientation: .up)
    }

    /// Decode one avatar file by bare file name (any path components
    /// are stripped, same as AccountStore's avatar lookups).
    static func decode(
        fileName: String,
        directory: URL? = ColdStartCache.avatarsDirectory,
        maxPixelSize: Int = defaultMaxPixelSize
    ) -> UIImage? {
        guard let directory else { return nil }
        let url = directory.appendingPathComponent(
            (fileName as NSString).lastPathComponent
        )
        guard let attributes = try? FileManager.default
                  .attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0, size <= maxFileBytes,
              let data = try? Data(contentsOf: url),
              data.count <= maxFileBytes
        else { return nil }
        return decode(data: data, maxPixelSize: maxPixelSize)
    }

    /// Pre-decode every snapshot entry that has an image avatar,
    /// bounded-concurrency so cold start does not saturate all
    /// cores. Selected account first, then list order, so the
    /// visible tile lands earliest. Missing files are skipped.
    static func predecode(
        entries: [AccountListSnapshot.Entry],
        selectedAccountID: UUID? = nil,
        maxPixelSize: Int = defaultMaxPixelSize,
        concurrency: Int = 4
    ) async -> [UUID: UIImage] {
        let withImages = entries.filter { $0.avatarImageFileName != nil }
        let ordered = withImages.sorted { lhs, rhs in
            (lhs.id == selectedAccountID) && (rhs.id != selectedAccountID)
        }
        let limit = max(1, min(concurrency, 8))
        var result: [UUID: UIImage] = [:]
        var index = 0
        while index < ordered.count {
            if Task.isCancelled { break }
            let batch = Array(ordered[index..<min(index + limit, ordered.count)])
            index += batch.count
            let decoded = await withTaskGroup(
                of: (UUID, UIImage?).self
            ) { group in
                for entry in batch {
                    group.addTask(priority: .utility) {
                        guard let fileName = entry.avatarImageFileName
                        else { return (entry.id, nil) }
                        return (entry.id, decode(
                            fileName: fileName, maxPixelSize: maxPixelSize
                        ))
                    }
                }
                var pairs: [(UUID, UIImage?)] = []
                for await pair in group { pairs.append(pair) }
                return pairs
            }
            for (id, image) in decoded {
                if let image { result[id] = image }
            }
        }
        return result
    }
}

/// Main-actor cache of pre-decoded avatars keyed by file name.
/// NSCache evicts under memory pressure on its own; the cost limit
/// (~32 MB of bitmaps) bounds it well before that.
@MainActor
final class AvatarPredecodeCache: ObservableObject {
    static let shared = AvatarPredecodeCache()

    /// Bumped when a prewarm lands new images, so first-screen
    /// tiles showing letter placeholders re-render once.
    @Published private(set) var version = 0

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    /// Files a prewarm is currently decoding. A second
    /// prewarm (onAppear can fire again, or overlap the
    /// first) must not decode the same files concurrently:
    /// the cache check alone cannot see in-flight work.
    private var prewarmInFlightFileNames: Set<String> = []

    func image(fileName: String) -> UIImage? {
        cache.object(forKey: (fileName as NSString).lastPathComponent as NSString)
    }

    func store(_ image: UIImage, fileName: String) {
        let key = (fileName as NSString).lastPathComponent as NSString
        let cost = Int(image.size.width * image.scale)
            * Int(image.size.height * image.scale) * 4
        cache.setObject(image, forKey: key, cost: max(cost, 1))
    }

    /// Decode all snapshot avatars off the main actor and fill the
    /// cache. Already-cached files are skipped.
    func prewarm(
        snapshot: AccountListSnapshot?,
        maxPixelSize: Int = AvatarImagePredecoder.defaultMaxPixelSize
    ) async {
        guard let snapshot else { return }
        // Cap the prewarm to the selected account plus the
        // first screenful: decoding hundreds of avatars at cold
        // start would compete with the first web view for CPU
        // and memory. The rest decode on demand as before.
        var ordered = snapshot.entries
        if let selectedID = snapshot.selectedAccountID,
           let index = ordered.firstIndex(where: { $0.id == selectedID }) {
            let selected = ordered.remove(at: index)
            ordered.insert(selected, at: 0)
        }
        // Dedupe by file name (entries can share one avatar
        // file) and against in-flight prewarms, not just the
        // landed cache.
        var seenFileNames: Set<String> = []
        let missing = ordered.prefix(24).filter { entry in
            guard let fileName = entry.avatarImageFileName
            else { return false }
            let key = (fileName as NSString).lastPathComponent
            guard seenFileNames.insert(key).inserted,
                  !prewarmInFlightFileNames.contains(key)
            else { return false }
            return image(fileName: fileName) == nil
        }
        guard !missing.isEmpty else { return }
        let inFlightKeys = Set(missing.compactMap {
            $0.avatarImageFileName.map {
                ($0 as NSString).lastPathComponent
            }
        })
        prewarmInFlightFileNames.formUnion(inFlightKeys)
        defer {
            prewarmInFlightFileNames.subtract(inFlightKeys)
        }
        let decoded = await AvatarImagePredecoder.predecode(
            entries: missing,
            selectedAccountID: snapshot.selectedAccountID,
            maxPixelSize: maxPixelSize
        )
        guard !decoded.isEmpty else { return }
        let byID = Dictionary(
            missing.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for (id, image) in decoded {
            if let fileName = byID[id]?.avatarImageFileName {
                store(image, fileName: fileName)
            }
        }
        version += 1
    }

}

// MARK: - B1 First-screen account bar

/// First-frame account bar rendered purely from the snapshot,
/// shown while AccountStore is still loading. Taps report the account id; the caller selects through
/// the normal path once the store is ready (or queues the id).
struct ColdStartAccountBarView: View {
    var snapshot: AccountListSnapshot
    var onSelect: (UUID) -> Void = { _ in }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
                ForEach(snapshot.entries) { entry in
                    Button {
                        onSelect(entry.id)
                    } label: {
                        HStack(spacing: 8) {
                            avatarTile(entry)
                            Text(entry.name)
                                .font(.subheadline)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .surfaceCapsule(
                        tint: entry.id == snapshot.selectedAccountID
                            ? entry.color.opacity(0.55) : nil
                    )
                    .accessibilityLabel(entry.name)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private func avatarTile(_ entry: AccountListSnapshot.Entry) -> some View {
        Text(entry.avatarDisplayText)
            .font(.caption.bold())
            .foregroundColor(.white)
            .frame(width: 28, height: 28)
            .background(entry.color, in: Circle())
    }
}

// MARK: - Cold-start skeleton first screen (1.5.7 (55))

/// Static cached first screen shown over the first dynamic
/// page while it loads behind it. Deliberately inert: fixed
/// placeholder bars, one system spinner, no shimmer loop, no
/// timers, no image decode -- the whole point is to cost
/// ~nothing while the WebContent process does the heavy work.
/// Background matches the web view's theme background so the
/// fade-out has no colour jump. Account identity comes from
/// the synchronously loaded store (same data the B1 snapshot
/// bar shows), never from the network.
struct ColdSkeletonView: View {
    var accountName: String
    var avatarDisplayText: String
    var color: Color
    var dark: Bool
    var loadingText: String

    var body: some View {
        ZStack {
            (dark
                ? Color(red: 0.05, green: 0.055, blue: 0.067)
                : Color(red: 0.957, green: 0.965, blue: 0.976))
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Text(avatarDisplayText)
                    .font(.title2.bold())
                    .foregroundColor(.white)
                    .frame(width: 56, height: 56)
                    .background(color, in: Circle())
                Text(accountName)
                    .font(.headline)
                    .foregroundColor(dark ? .white : .primary)
                    .lineLimit(1)
                VStack(alignment: .leading, spacing: 10) {
                    bar(width: 220)
                    bar(width: 300)
                    bar(width: 260)
                    bar(width: 180)
                }
                .padding(.top, 8)
                HStack(spacing: 8) {
                    ProgressView()
                    Text(loadingText)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 10)
            }
            .padding(24)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(loadingText)
    }

    private func bar(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.secondary.opacity(dark ? 0.25 : 0.18))
            .frame(width: width, height: 14)
    }
}

// MARK: - B3 Domain lock + C4 tracker blocking (WKContentRuleList)

/// JSON generation and compile caching for the two content rule
/// lists. Identifiers embed a SHA-256 prefix of the JSON, so a
/// changed rule set compiles under a new identifier instead of
/// silently reusing WebKit's on-disk cached list for the old one.
///
/// B3 semantics: only top-level document navigations are locked
/// (`resource-type: document`). Subresources (scripts, images, API
/// calls to Meta CDNs) are untouched, so muse.ai itself keeps
/// working; what is blocked is navigating the page away to any
/// host that is not muse.ai or a subdomain of it. The match is a
/// host-anchored regex, so look-alikes (`evilmuse.ai`,
/// `muse.ai.evil.example`, `muse.ai@evil.example`) do not pass.
/// about:blank / about:srcdoc stay allowed for WebKit internals.
///
/// The default allowance includes the auth domains URLPolicy
/// keeps in-app, so Meta / Google / Apple sign-in keeps working
/// while the lock is on; http on an allowed host also passes
/// (the navigation delegate upgrades it to https).
enum ContentRuleLists {
    /// Domains the lock always allows: muse.ai and subdomains.
    static let lockedDomains = ["muse.ai"]

    /// Sign-in domains URLPolicy keeps in-app; opt-in extra
    /// allowance for the lock (see caveat above).
    static let authDomains = [
        "meta.ai", "meta.com", "facebook.com", "instagram.com",
        "accounts.google.com", "appleid.apple.com"
    ]

    /// C4 tracking domains. Deliberately no facebook.com /
    /// instagram.com / google.com here: those carry sign-in.
    /// connect.facebook.net (Pixel SDK) and the Google ads /
    /// analytics hosts are the tracking surfaces.
    static let trackerDomains = [
        "google-analytics.com", "googletagmanager.com",
        "doubleclick.net", "googlesyndication.com",
        "googleadservices.com", "connect.facebook.net",
        "analytics.twitter.com", "ads-twitter.com",
        "bat.bing.com", "clarity.ms", "hotjar.com",
        "segment.io", "segment.com", "mixpanel.com",
        "amplitude.com", "fullstory.com", "mouseflow.com",
        "quantserve.com", "scorecardresearch.com",
        "adsrvr.org", "criteo.com", "criteo.net",
        "taboola.com", "outbrain.com", "amazon-adsystem.com",
        "adnxs.com", "rubiconproject.com", "pubmatic.com",
        "openx.net", "casalemedia.com", "smartadserver.com",
        "yieldmo.com", "33across.com", "liadm.com",
        "ads.linkedin.com", "snap.licdn.com", "px.ads.linkedin.com",
        "analytics.tiktok.com", "business-api.tiktok.com"
    ]

    // MARK: JSON generation

    /// Host-anchored URL filter matching https URLs on `domain`
    /// or any subdomain, with optional port. WebKit's rule regex
    /// has no lookahead, hence the block-all + ignore-previous
    /// construction in the lock instead of a negative match.
    static func hostURLFilter(domain: String) -> String {
        let escaped = domain
            .lowercased()
            .replacingOccurrences(of: ".", with: "\\.")
        return "^https?://([a-z0-9-]+\\.)*\(escaped)(:[0-9]+)?([/?#].*)?$"
    }

    /// A domain is usable in a rule only if it is a plain host
    /// name: labels of letters/digits/hyphens separated by dots.
    /// Anything else (scheme, path, wildcard, regex metachars)
    /// is rejected rather than escaped into a surprising rule.
    static func isValidRuleDomain(_ domain: String) -> Bool {
        let lowered = domain.lowercased()
        guard lowered.count >= 4, lowered.utf8.count <= 253,
              lowered.contains("."),
              !lowered.hasPrefix("."), !lowered.hasSuffix("."),
              !lowered.hasPrefix("-"), !lowered.hasSuffix("-")
        else { return false }
        return lowered.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber
                           || $0 == "-" || $0 == ".")
        } && !lowered.contains("..")
    }

    /// B3 rule-list JSON. Rule order matters: the blanket document
    /// block comes first, then one ignore-previous-rules entry per
    /// allowed domain (and for about: URLs) cancels it.
    /// Cached default JSON + identifiers: applyCached runs on
    /// every web-view creation, and re-serializing ~40 tracker
    /// rules + SHA-256 there was avoidable main-actor work.
    static let domainLockJSONCached = domainLockJSON()
    static let trackerBlockingJSONCached = trackerBlockingJSON()
    static let domainLockIdentifier = identifier(
        prefix: "feature-domain-lock", json: domainLockJSONCached
    )
    static let trackerBlockingIdentifier = identifier(
        prefix: "feature-tracker-blocking",
        json: trackerBlockingJSONCached
    )

    static func domainLockJSON(
        allowedDomains: [String] = lockedDomains + authDomains
    ) -> String {
        var rules: [[String: Any]] = [
            [
                "trigger": [
                    "url-filter": ".*",
                    "resource-type": ["document"]
                ],
                "action": ["type": "block"]
            ],
            [
                "trigger": [
                    "url-filter": "^about:(blank|srcdoc)$",
                    "resource-type": ["document"]
                ],
                "action": ["type": "ignore-previous-rules"]
            ]
        ]
        for domain in allowedDomains where isValidRuleDomain(domain) {
            rules.append([
                "trigger": [
                    "url-filter": hostURLFilter(domain: domain),
                    "resource-type": ["document"]
                ],
                "action": ["type": "ignore-previous-rules"]
            ])
        }
        return jsonString(rules)
    }

    /// C4 rule-list JSON: block third-party subresources from
    /// tracking domains. Document navigations are excluded (B3
    /// owns those), and first-party loads are excluded so a
    /// tracker domain serving its own page assets is unaffected.
    static func trackerBlockingJSON(
        domains: [String] = trackerDomains
    ) -> String {
        let resourceTypes = [
            "script", "image", "style-sheet", "font",
            "media", "raw", "svg-document"
        ]
        var seen = Set<String>()
        var rules: [[String: Any]] = []
        for domain in domains {
            let lowered = domain.lowercased()
            guard isValidRuleDomain(lowered),
                  seen.insert(lowered).inserted else { continue }
            rules.append([
                "trigger": [
                    "url-filter": hostURLFilter(domain: lowered),
                    "resource-type": resourceTypes,
                    "load-type": ["third-party"]
                ],
                "action": ["type": "block"]
            ])
        }
        return jsonString(rules)
    }

    private static func jsonString(_ rules: [[String: Any]]) -> String {
        guard let data = try? JSONSerialization.data(
                  withJSONObject: rules, options: [.sortedKeys]
              ),
              let string = String(data: data, encoding: .utf8)
        else { return "[]" }
        return string
    }

    static func identifier(prefix: String, json: String) -> String {
        let digest = SHA256.hash(data: Data(json.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(hex.prefix(16))"
    }

    // MARK: Compile cache + installation

    /// Kick off compilation of whichever lists the current flags
    /// enable, so `applyCached` can install synchronously when a
    /// web view is created. Safe to call repeatedly.
    @MainActor
    static func prewarm() {
        Task {
            if FeatureFlags.domainLockEnabled {
                _ = try? await ContentRuleListCache.shared.ruleList(
                    identifier: domainLockIdentifier,
                    json: domainLockJSONCached
                )
            }
            if FeatureFlags.trackerBlockingEnabled {
                _ = try? await ContentRuleListCache.shared.ruleList(
                    identifier: trackerBlockingIdentifier,
                    json: trackerBlockingJSONCached
                )
            }
        }
    }

    /// Synchronous install of already-compiled lists, for the
    /// web-view creation path where awaiting is not possible.
    /// Lists that are not compiled yet keep any previously
    /// installed list (never fail open); call `prewarm()` at
    /// launch, or `apply(to:)` for the async path. Toggling
    /// a flag off removes its list.
    /// Per-controller apply generation: a slow compile from an
    /// older apply must never overwrite a newer install.
    @MainActor
    private static var generations: [ObjectIdentifier: Int] = [:]

    /// Controllers with an apply() compile in flight, by
    /// count (several applies for one controller can overlap).
    /// Generation pruning must retain these entries: dropping
    /// one made the in-flight apply's post-compile check
    /// (`generations[key] == generation`) fail and silently
    /// discard a valid rule update (fail-closed, but lost).
    @MainActor
    private static var inFlightGenerations:
        [ObjectIdentifier: Int] = [:]

    /// What is currently installed on each controller, by
    /// feature. A failed compile must retain the previously
    /// installed list (fail closed), which requires knowing
    /// what "previously" was; the controller reference is
    /// weak so a deallocated controller's entry can never
    /// alias a new one reusing its address.
    @MainActor
    private final class InstalledLists {
        weak var controller: WKUserContentController?
        var lock: WKContentRuleList?
        var tracker: WKContentRuleList?
        init(_ controller: WKUserContentController) {
            self.controller = controller
        }
    }

    @MainActor private static var installed:
        [ObjectIdentifier: InstalledLists] = [:]

    @MainActor
    private static func installedLists(
        for controller: WKUserContentController
    ) -> InstalledLists {
        let key = ObjectIdentifier(controller)
        if let existing = installed[key],
           existing.controller === controller {
            return existing
        }
        let fresh = InstalledLists(controller)
        installed = installed.filter {
            $0.value.controller != nil
        }
        installed[key] = fresh
        return fresh
    }

    /// Rebuilds the controller's lists from the final set
    /// (retained lists included): removeAll+re-add is the
    /// only WKUserContentController API, and doing it with
    /// the final set means a compile failure never leaves
    /// fewer lists than before the apply.
    @MainActor
    private static func install(
        lock: WKContentRuleList?,
        tracker: WKContentRuleList?,
        on controller: WKUserContentController
    ) {
        controller.removeAllContentRuleLists()
        if let lock { controller.add(lock) }
        if let tracker { controller.add(tracker) }
        let record = installedLists(for: controller)
        record.lock = lock
        record.tracker = tracker
    }

    @MainActor
    private static func nextGeneration(
        for controller: WKUserContentController
    ) -> Int {
        let key = ObjectIdentifier(controller)
        let next = (generations[key] ?? 0) + 1
        generations[key] = next
        if generations.count > 64 {
            // Prune only settled entries: the current
            // controller and every controller with an apply
            // still in flight keep their generation, so a
            // long session creating >64 controllers cannot
            // discard an in-flight rule update. Settled
            // entries are safe to drop -- a later apply for
            // that controller just restarts its count, and
            // no stale apply remains to alias the new count
            // (an in-flight apply retains its controller, so
            // its address cannot be reused either).
            generations = generations.filter { entry in
                entry.key == key
                    || (inFlightGenerations[entry.key] ?? 0) > 0
            }
        }
        return next
    }

    @MainActor
    static func applyCached(to controller: WKUserContentController) {
        // No generation bump (57 P1-10): bumping invalidated
        // an in-flight apply() compile, so the fresh list
        // never installed and the controller stayed fail-open
        // (or on a stale list) until the next flag change.
        // apply() instead re-checks the flags before
        // installing, so a disable landing mid-compile still
        // wins without killing the compile's result.
        // Cached-only fast path must not strip an installed
        // list merely because its replacement is not compiled
        // yet (a fail-open window on every rebuild before the
        // async compile landed). A disabled feature is
        // removed; an enabled one keeps whatever is already
        // installed until apply() compiles the fresh list.
        let record = installedLists(for: controller)
        let lock = FeatureFlags.domainLockEnabled
            ? (ContentRuleListCache.shared.cached(
                   identifier: domainLockIdentifier
               ) ?? record.lock)
            : nil
        let tracker = FeatureFlags.trackerBlockingEnabled
            ? (ContentRuleListCache.shared.cached(
                   identifier: trackerBlockingIdentifier
               ) ?? record.tracker)
            : nil
        install(lock: lock, tracker: tracker, on: controller)
    }

    /// Async install: compiles if needed, then replaces the
    /// controller's lists. Use when flags change for live web
    /// views; reload the page afterwards for full effect.
    @MainActor
    static func apply(to controller: WKUserContentController) async {
        // Compile first, replace after: the controller is never
        // left rule-less during compilation, and a stale apply
        // finishing late cannot overwrite a newer one.
        let generation = nextGeneration(for: controller)
        let generationKey = ObjectIdentifier(controller)
        inFlightGenerations[generationKey, default: 0] += 1
        defer {
            let remaining =
                (inFlightGenerations[generationKey] ?? 1) - 1
            if remaining > 0 {
                inFlightGenerations[generationKey] = remaining
            } else {
                inFlightGenerations.removeValue(
                    forKey: generationKey
                )
            }
        }
        let wantLock = FeatureFlags.domainLockEnabled
        let wantTracker = FeatureFlags.trackerBlockingEnabled
        var lockList: WKContentRuleList?
        var trackerList: WKContentRuleList?
        if wantLock {
            lockList = try? await ContentRuleListCache.shared.ruleList(
                identifier: domainLockIdentifier,
                json: domainLockJSONCached
            )
        }
        if wantTracker {
            trackerList = try? await ContentRuleListCache.shared
                .ruleList(
                    identifier: trackerBlockingIdentifier,
                    json: trackerBlockingJSONCached
                )
        }
        guard generations[ObjectIdentifier(controller)]
            == generation else { return }
        // Flags flipped while compiling (applyCached already
        // installed the disabled state without bumping the
        // generation, 57 P1-10): do not resurrect a list the
        // user just turned off.
        guard FeatureFlags.domainLockEnabled == wantLock,
              FeatureFlags.trackerBlockingEnabled == wantTracker
        else { return }
        // Compile failure retains the previously installed
        // list for that feature instead of failing open: the
        // old code removed everything and re-added only the
        // lists that compiled, so one bad compile silently
        // disabled the domain lock / tracker blocking until
        // the next rebuild. Only an intentional disable
        // removes a list. (First-ever install with a failed
        // compile has nothing to retain; the next apply
        // retries the compile.)
        let record = installedLists(for: controller)
        let finalLock = wantLock ? (lockList ?? record.lock) : nil
        let finalTracker = wantTracker
            ? (trackerList ?? record.tracker) : nil
        install(
            lock: finalLock, tracker: finalTracker,
            on: controller
        )
    }
}

/// In-memory cache over WKContentRuleListStore. WebKit also caches
/// compiled lists on disk by identifier; the lookup-first path
/// makes repeat launches cheap. Main-actor isolated because rule
/// lists are installed on user content controllers there.
@MainActor
final class ContentRuleListCache {
    static let shared = ContentRuleListCache()

    private var cache: [String: WKContentRuleList] = [:]
    /// Token per in-flight compile plus a generation bumped by
    /// removeAll(): a compile that started before a clear must
    /// neither refill the cache after it nor evict a newer
    /// registration for the same identifier when it lands.
    private var inFlight: [
        String: (token: UUID, task: Task<WKContentRuleList, Error>)
    ] = [:]
    private var generation = 0

    func cached(identifier: String) -> WKContentRuleList? {
        cache[identifier]
    }

    func ruleList(
        identifier: String, json: String
    ) async throws -> WKContentRuleList {
        if let cached = cache[identifier] { return cached }
        if let entry = inFlight[identifier] {
            let token = entry.token
            let gen = generation
            do {
                let list = try await entry.task.value
                if gen == generation,
                   inFlight[identifier]?.token == token {
                    cache[identifier] = list
                    inFlight[identifier] = nil
                }
                return list
            } catch {
                if inFlight[identifier]?.token == token {
                    inFlight[identifier] = nil
                }
                throw error
            }
        }
        let token = UUID()
        let gen = generation
        let task = Task<WKContentRuleList, Error> {
            guard let store = WKContentRuleListStore.default() else { throw ContentRuleListError.lookupFailed }
            // One shared 10 s budget for lookup + compile:
            // 10 s each let a slow lookup plus a slow
            // compile park every joiner for 20 s.
            let deadline = Date().addingTimeInterval(
                Self.ruleListTimeout
            )
            do {
                return try await Self.lookUp(
                    store: store, identifier: identifier,
                    timeout: max(
                        0.1, deadline.timeIntervalSinceNow
                    )
                )
            } catch ContentRuleListError.timedOut {
                // A wedged store must not queue a compile
                // behind the hung lookup for a second timeout
                // window; fail now so ruleList() clears the
                // in-flight entry and the next call retries
                // against a (hopefully) recovered store.
                throw ContentRuleListError.timedOut
            } catch {
                // Not compiled yet (the normal first-launch
                // path): fall through to compile below.
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.05 else {
                throw ContentRuleListError.timedOut
            }
            return try await Self.compile(
                store: store, identifier: identifier,
                json: json, timeout: remaining
            )
        }
        inFlight[identifier] = (token: token, task: task)
        do {
            let list = try await task.value
            // Only the still-registered compile of the current
            // generation may refill the cache; a stale landing
            // (removeAll ran, or a newer compile registered)
            // returns its list to its caller and touches nothing.
            if gen == generation,
               inFlight[identifier]?.token == token {
                cache[identifier] = list
                inFlight[identifier] = nil
            }
            return list
        } catch {
            if inFlight[identifier]?.token == token {
                inFlight[identifier] = nil
            }
            throw error
        }
    }

    func removeAll() {
        generation += 1
        cache.removeAll()
        // In-flight compilations are not cancelled (WebKit's
        // compile cannot be recalled and awaiters still get
        // their list), but the generation bump + token check
        // in ruleList() fence their landing: no cache refill
        // after the clear, and no evicting a registration made
        // after it. WebKit's on-disk store is left alone:
        // identifiers are content-addressed.
        inFlight.removeAll()
    }

    /// Hard bound shared by the lookUp + compile
    /// round-trips of one ruleList call. Neither
    /// WebKit callback is guaranteed: a wedged rule-list
    /// store otherwise parked this task (and every joiner
    /// awaiting the same in-flight entry) forever, so the
    /// in-flight slot never cleared and no later apply could
    /// ever retry -- the lists silently never installed for
    /// the process lifetime. On timeout the task throws,
    /// ruleList() clears the in-flight entry, and the next
    /// call starts fresh; a late WebKit callback is dropped
    /// by the resume-once box (a compile that lands late
    /// still reaches WebKit's on-disk store, so the retry's
    /// lookup finds it).
    private static let ruleListTimeout: TimeInterval = 10

    private static func withTimeout(
        _ timeout: TimeInterval,
        _ start: (RuleListContinuationBox) -> Void
    ) async throws -> WKContentRuleList {
        try await withCheckedThrowingContinuation { continuation in
            let box = RuleListContinuationBox(continuation)
            box.armTimeout(after: max(0.1, timeout))
            start(box)
        }
    }

    private static func lookUp(
        store: WKContentRuleListStore, identifier: String,
        timeout: TimeInterval
    ) async throws -> WKContentRuleList {
        try await withTimeout(timeout) { box in
            store.lookUpContentRuleList(
                forIdentifier: identifier
            ) { list, error in
                if let list {
                    box.resume(returning: list)
                } else {
                    box.resume(throwing: error
                        ?? ContentRuleListError.lookupFailed)
                }
            }
        }
    }

    private static func compile(
        store: WKContentRuleListStore, identifier: String,
        json: String, timeout: TimeInterval
    ) async throws -> WKContentRuleList {
        try await withTimeout(timeout) { box in
            store.compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: json
            ) { list, error in
                if let list {
                    box.resume(returning: list)
                } else {
                    box.resume(throwing: error
                        ?? ContentRuleListError.compileFailed)
                }
            }
        }
    }
}

/// Resume-once bridge between a WebKit completion handler
/// (thread not guaranteed) and the 10 s timeout work item
/// on the main queue: whichever fires first resumes the
/// continuation, the loser is dropped. Lock-protected
/// because the two can race on different threads.
private final class RuleListContinuationBox:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var continuation:
        CheckedContinuation<WKContentRuleList, Error>?
    private var timeoutWorkItem: DispatchWorkItem?

    init(
        _ continuation:
            CheckedContinuation<WKContentRuleList, Error>
    ) {
        self.continuation = continuation
    }

    /// Arm before starting the WebKit call, so no
    /// completion can resume the box before the timeout
    /// exists to cancel.
    func armTimeout(after timeout: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.resume(
                throwing: ContentRuleListError.timedOut
            )
        }
        lock.lock()
        timeoutWorkItem = work
        lock.unlock()
        DispatchQueue.main.asyncAfter(
            deadline: .now() + timeout,
            execute: work
        )
    }

    func resume(returning list: WKContentRuleList) {
        take()?.resume(returning: list)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take()
        -> CheckedContinuation<WKContentRuleList, Error>?
    {
        lock.lock()
        defer { lock.unlock() }
        guard let pending = continuation else { return nil }
        continuation = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        return pending
    }
}

enum ContentRuleListError: Error {
    case lookupFailed
    case compileFailed
    case timedOut
}

// MARK: - B3/C4 Settings section

/// Drop-in Form section for SettingsView: the B3 domain-lock
/// + C4 tracker-blocking toggles. `onRulesChanged` fires after
/// a rule toggle flips so the caller can re-apply rule lists
/// to live web views and reload. Appearance (light/dark)
/// follows the system; the former typography-density picker
/// (persisted but consumed by no view) was removed in the 68
/// audit cleanup -- its old UserDefaults key is simply never
/// read again.
struct FeatureSettingsSection: View {
    var language: LanguageMode
    var onRulesChanged: () -> Void = {}

    @State private var domainLockEnabled = FeatureFlags.domainLockEnabled
    @State private var trackerBlockingEnabled =
        FeatureFlags.trackerBlockingEnabled

    private func t(_ key: String) -> String {
        FeatureL10n.text(key, language: language)
    }

    var body: some View {
        // Rows only: SettingsView owns the section header
        // (浏览与安全) so the desktop-UA row joins this
        // group, per the approved settings design.
        Toggle(isOn: domainLockBinding) {
            SettingsRowLabel(
                title: t("feature_domain_lock"),
                subtitle: t("feature_domain_lock_note"),
                systemImage: "lock.fill",
                color: .purple
            )
        }
        Toggle(isOn: trackerBlockingBinding) {
            SettingsRowLabel(
                title: t("feature_tracker_blocking"),
                subtitle: t("feature_tracker_blocking_note"),
                systemImage: "shield.fill",
                color: .teal
            )
        }
    }

    private var domainLockBinding: Binding<Bool> {
        Binding(
            get: { domainLockEnabled },
            set: { value in
                domainLockEnabled = value
                FeatureFlags.domainLockEnabled = value
                ContentRuleLists.prewarm()
                onRulesChanged()
            }
        )
    }

    private var trackerBlockingBinding: Binding<Bool> {
        Binding(
            get: { trackerBlockingEnabled },
            set: { value in
                trackerBlockingEnabled = value
                FeatureFlags.trackerBlockingEnabled = value
                ContentRuleLists.prewarm()
                onRulesChanged()
            }
        )
    }
}

// MARK: - B7 Request governance: token bucket + concurrency + retry

/// Actor governing outbound requests (avatar fetches, identity /
/// avatar probes, update checks): per-key token-bucket throttling,
/// a global bounded-concurrency gate with FIFO waiters, and
/// exponential-backoff retry with full jitter.
///
/// Ordering guarantee: a caller first spends tokens, then takes a
/// concurrency slot, so throttled callers never hold slots. Retry
/// releases both between attempts; backoff holds nothing.
/// Cancellation is honoured while waiting for tokens, while queued
/// for a slot, and during backoff sleep.
actor RequestGovernor {
    struct Configuration: Equatable {
        /// Burst size per key.
        var bucketCapacity: Double
        /// Sustained rate per key, tokens per second.
        var refillPerSecond: Double
        /// Global in-flight cap across all keys.
        var maxConcurrent: Int

        init(
            bucketCapacity: Double = 20,
            refillPerSecond: Double = 5,
            maxConcurrent: Int = 4
        ) {
            // NaN/inf must not slip through min/max (NaN compares
            // false everywhere and would poison the bucket math).
            self.bucketCapacity = bucketCapacity.isFinite
                ? min(max(bucketCapacity, 1), 10_000) : 20
            self.refillPerSecond = refillPerSecond.isFinite
                ? min(max(refillPerSecond, 0.01), 10_000) : 5
            self.maxConcurrent = min(max(maxConcurrent, 1), 64)
        }

        static let `default` = Configuration()
        /// Avatar downloads: small files, allow a bigger burst.
        static let avatarFetch = Configuration(
            bucketCapacity: 30, refillPerSecond: 10, maxConcurrent: 6
        )
        /// Page probes: expensive DOM scans, keep them sparse.
        static let pageProbe = Configuration(
            bucketCapacity: 4, refillPerSecond: 0.5, maxConcurrent: 2
        )
    }

    /// Dedicated governors so the pageProbe/avatarFetch
    /// configurations actually govern their call sites (a single
    /// shared default instance made those configs dead code).
    static let sharedPageProbe = RequestGovernor(
        configuration: .pageProbe
    )
    static let sharedAvatarFetch = RequestGovernor(
        configuration: .avatarFetch
    )

    private let configuration: Configuration
    private var buckets: [String: Bucket] = [:]
    private var bucketOrder: [String] = []
    private var inFlight = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private struct Bucket {
        var tokens: Double
        var lastRefill: Date
    }

    /// Cap on distinct throttle keys; beyond it the oldest bucket
    /// is dropped (it refills to full anyway when recreated after
    /// a long idle gap, so this only bounds memory).
    private static let maxTrackedKeys = 256

    init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    /// Run one operation under throttle + concurrency gate.
    /// `key` scopes the token bucket (e.g. per account id or per
    /// host); `cost` is tokens spent (default 1).
    func run<T: Sendable>(
        key: String = "default",
        cost: Double = 1,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let spend = try await acquireTokens(key: key, cost: cost)
        var slotAcquired = false
        do {
            try await acquireSlot()
            slotAcquired = true
            // Cancelled while queued: do not start the operation
            // just because the slot was granted first.
            try Task.checkCancellation()
        } catch {
            if slotAcquired { releaseSlot() }
            // Cancelled before the operation ever started (queued
            // for a slot, or granted-then-cancelled): the tokens
            // bought nothing, so refund them instead of throttling
            // the next real request. Once the operation starts its
            // cost stands, cancelled mid-flight or not.
            if error is CancellationError || Task.isCancelled {
                refundTokens(key: key, amount: spend)
            }
            throw error
        }
        do {
            let value = try await operation()
            releaseSlot()
            return value
        } catch {
            releaseSlot()
            throw error
        }
    }

    /// Return tokens spent by a run cancelled before it started.
    /// Capped at bucket capacity; a bucket evicted/recreated in
    /// the meantime starts full anyway, so a missing bucket is
    /// a no-op rather than a fresh full-plus-refund bucket.
    private func refundTokens(key: String, amount: Double) {
        guard amount > 0, var bucket = buckets[key] else { return }
        bucket.tokens = min(
            configuration.bucketCapacity, bucket.tokens + amount
        )
        buckets[key] = bucket
    }

    /// Run with exponential-backoff retry. Delay before attempt
    /// n+1 is uniform in [0, min(maxDelay, baseDelay * 2^(n-1))]
    /// (full jitter), floored at 50 ms. `shouldRetry` decides per
    /// error; the default retries transient network errors and
    /// HTTP 408/429/5xx (see `isRetryable`). CancellationError is
    /// never retried. If the error carries a Retry-After hint via
    /// `retryAfter` (seconds), it raises the delay floor, capped
    /// at maxDelay.
    func runWithRetry<T: Sendable>(
        key: String = "default",
        cost: Double = 1,
        maxAttempts: Int = 3,
        baseDelay: TimeInterval = 0.5,
        maxDelay: TimeInterval = 30,
        shouldRetry: @Sendable (Error) -> Bool = { RequestGovernor.isRetryable($0) },
        retryAfter: @Sendable (Error) -> TimeInterval? = {
            ($0 as? GovernedHTTPError)?.retryAfterSeconds
        },
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let attempts = min(max(maxAttempts, 1), 10)
        var attempt = 1
        while true {
            do {
                return try await run(key: key, cost: cost, operation: operation)
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                }
                guard attempt < attempts, shouldRetry(error) else {
                    throw error
                }
                let safeBase = baseDelay.isFinite
                    ? min(max(baseDelay, 0), 3600) : 0.5
                let safeMax = maxDelay.isFinite
                    ? min(max(maxDelay, 0.05), 3600) : 30
                let cap = min(
                    safeMax,
                    safeBase * pow(2.0, Double(attempt - 1))
                )
                var delay = Double.random(
                    in: 0...max(cap.isFinite ? cap : 0.05, 0.05)
                )
                if let hint = retryAfter(error),
                   hint.isFinite, hint > delay {
                    delay = min(hint, safeMax)
                }
                delay = delay.isFinite ? max(delay, 0.05) : 0.05
                attempt += 1
                try await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000)
                )
            }
        }
    }

    /// Default retry classification: transient URLError codes and
    /// HTTP 408 / 429 / 5xx. Other errors (decoding, 4xx, TLS)
    /// fail fast.
    nonisolated static func isRetryable(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost,
                 .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet, .internationalRoamingOff,
                 .callIsActive, .dataNotAllowed,
                 .cannotLoadFromNetwork:
                return true
            default:
                return false
            }
        }
        if let httpError = error as? GovernedHTTPError {
            return httpError.statusCode == 408
                || httpError.statusCode == 429
                || (500...599).contains(httpError.statusCode)
        }
        return false
    }

    /// Parse a Retry-After header value (delta-seconds form; the
    /// HTTP-date form is ignored) into a delay hint.
    nonisolated static func retryAfterSeconds(
        headerValue: String?
    ) -> TimeInterval? {
        guard let headerValue,
              let seconds = TimeInterval(
                  headerValue.trimmingCharacters(in: .whitespaces)
              ),
              seconds.isFinite, seconds >= 0 else { return nil }
        return min(seconds, 3600)
    }

    // MARK: Token bucket

    /// Spends tokens, returning the normalised amount actually
    /// spent so a pre-start cancellation can refund exactly it.
    private func acquireTokens(
        key: String, cost: Double
    ) async throws -> Double {
        let spend = cost.isFinite
            ? min(max(cost, 0.01), configuration.bucketCapacity)
            : 1
        while true {
            try Task.checkCancellation()
            let now = Date()
            var bucket = buckets[key] ?? Bucket(
                tokens: configuration.bucketCapacity, lastRefill: now
            )
            let elapsed = now.timeIntervalSince(bucket.lastRefill)
            if !bucket.tokens.isFinite {
                bucket.tokens = configuration.bucketCapacity
            }
            if elapsed > 0, elapsed.isFinite {
                bucket.tokens = min(
                    configuration.bucketCapacity,
                    bucket.tokens + elapsed * configuration.refillPerSecond
                )
                if !bucket.tokens.isFinite {
                    bucket.tokens = configuration.bucketCapacity
                }
                bucket.lastRefill = now
            }
            if bucket.tokens >= spend {
                bucket.tokens -= spend
                store(bucket, forKey: key)
                return spend
            }
            store(bucket, forKey: key)
            let deficit = spend - bucket.tokens
            let wait = deficit / configuration.refillPerSecond
            // Sleep in bounded slices so cancellation and clock
            // changes stay responsive; loop re-checks the bucket,
            // which also handles competing spenders fairly enough
            // for client-side throttling.
            let slice = min(max(wait, 0.01), 1.0)
            try await Task.sleep(
                nanoseconds: UInt64(slice * 1_000_000_000)
            )
        }
    }

    private func store(_ bucket: Bucket, forKey key: String) {
        if buckets[key] == nil {
            bucketOrder.append(key)
            if bucketOrder.count > Self.maxTrackedKeys {
                let evicted = bucketOrder.removeFirst()
                buckets[evicted] = nil
            }
        }
        buckets[key] = bucket
    }

    // MARK: Concurrency gate (FIFO, cancellable)

    private func acquireSlot() async throws {
        try Task.checkCancellation()
        if inFlight < configuration.maxConcurrent, waiters.isEmpty {
            inFlight += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                // Runs synchronously on the actor before suspending.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if inFlight < configuration.maxConcurrent,
                          waiters.isEmpty {
                    inFlight += 1
                    continuation.resume()
                } else {
                    waiters.append((id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id })
        else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseSlot() {
        inFlight = max(inFlight - 1, 0)
        while inFlight < configuration.maxConcurrent, !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            inFlight += 1
            waiter.continuation.resume()
        }
    }
}

/// Wrap an HTTP status as an error so `RequestGovernor.isRetryable`
/// and retry-after hints can classify it.
struct GovernedHTTPError: Error, Equatable {
    var statusCode: Int
    var retryAfterSeconds: TimeInterval?
}

// MARK: - C5 App Intents: open a specific account (iOS 16+)

/// Pending "open this account" request written by the App Intent
/// and consumed by ContentView. UserDefaults (not just a
/// notification) because the intent may run before the app's UI
/// exists; the notification covers the already-foreground case.
enum PendingAccountOpen {
    static let notification = Notification.Name(
        "feature.pendingAccountOpen"
    )
    private static let defaultsKey = "feature.pendingOpenAccountID.v1"
    private static let stampKey = "feature.pendingOpenAccountAt.v1"
    /// A stale request (app killed before consuming) must not
    /// hijack a later manual launch.
    static let maxAge: TimeInterval = 120

    static func request(accountID: UUID) {
        let defaults = UserDefaults.standard
        defaults.set(accountID.uuidString, forKey: defaultsKey)
        defaults.set(Date().timeIntervalSince1970, forKey: stampKey)
        NotificationCenter.default.post(name: notification, object: nil)
    }

    /// Read-and-clear the pending account, if fresh.
    static func consume() -> UUID? {
        let defaults = UserDefaults.standard
        guard let raw = defaults.string(forKey: defaultsKey) else {
            return nil
        }
        let stamp = defaults.double(forKey: stampKey)
        defaults.removeObject(forKey: defaultsKey)
        defaults.removeObject(forKey: stampKey)
        // Age bounded both ways (57 P2): a future stamp
        // (clock change / tampered defaults) had negative
        // age and stayed "fresh" until real time caught up.
        let age = Date().timeIntervalSince1970 - stamp
        guard stamp > 0, age >= -60, age <= maxAge,
              let id = UUID(uuidString: raw) else { return nil }
        return id
    }

}

/// Account entity for Shortcuts / Siri. Backed by the B1 snapshot
/// so the query works in the intent process without booting
/// AccountStore or touching accounts.json.
@available(iOS 16.0, *)
struct MuseAccountEntity: AppEntity {
    var id: UUID
    var name: String

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(
            name: LocalizedStringResource("账号 / Account")
        )
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }

    static var defaultQuery = MuseAccountQuery()
}

@available(iOS 16.0, *)
struct MuseAccountQuery: EntityQuery {
    func entities(
        for identifiers: [UUID]
    ) async throws -> [MuseAccountEntity] {
        let entries = ColdStartCache.load()?.entries ?? []
        let byID = Dictionary(
            entries.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return identifiers.compactMap { id in
            byID[id].map { MuseAccountEntity(id: $0.id, name: $0.name) }
        }
    }

    func suggestedEntities() async throws -> [MuseAccountEntity] {
        (ColdStartCache.load()?.entries ?? []).map {
            MuseAccountEntity(id: $0.id, name: $0.name)
        }
    }
}

/// "Open Account" intent: brings the app forward and asks
/// ContentView (via PendingAccountOpen) to select the account
/// through the normal selection path, so web-view activation,
/// probing and persistence all behave as if the user tapped it.
@available(iOS 16.0, *)
struct OpenAccountIntent: AppIntent {
    static var title: LocalizedStringResource = "打开账号 / Open Account"
    static var description = IntentDescription(
        "在 MuseLauncher 中打开指定账号 / Open a specific account in MuseLauncher"
    )
    static var openAppWhenRun: Bool = true

    @Parameter(title: "账号 / Account")
    var account: MuseAccountEntity

    init() {}

    init(account: MuseAccountEntity) {
        self.account = account
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        PendingAccountOpen.request(accountID: account.id)
        return .result(dialog: "正在打开账号 / Opening account: \(account.name)")
    }
}

/// Registers the intent with Shortcuts / Siri / Spotlight.
/// Phrases must contain the application name placeholder.
@available(iOS 16.0, *)
struct MuseLauncherShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenAccountIntent(),
            phrases: [
                "用 \(.applicationName) 打开账号",
                "在 \(.applicationName) 打开账号",
                "Open an account in \(.applicationName)",
                "Open account with \(.applicationName)"
            ],
            shortTitle: "打开账号 / Open Account",
            systemImageName: "person.crop.circle"
        )
    }
}

// MARK: - B6 Share extension inbox (optional overlay build)
//
// The share extension (ShareExtension/, only in the optional
// project-share.yml overlay) writes one pending share into the
// app-group defaults; the app consumes it on foreground and
// fills the selected account's composer (never auto-sends).
// In the default build there is no app-group entitlement, the
// suite is empty, and consume() is a cheap no-op -- zero
// behaviour change and zero compile risk from the extension.
enum PendingShareInbox {
    static let appGroupID = "group.com.misskey24.muselauncher"
    static let defaultsKey = "ml.pendingShare.v1"
    static let maxAge: TimeInterval = 7 * 24 * 3600
    static let maxCharacters = 20_000

    struct Share: Equatable {
        var text: String
        var urlString: String?
        var receivedAt: Date

        /// What goes into the composer: text plus URL, or the
        /// URL alone. Capped so a hostile share cannot wedge
        /// the composer fill script.
        var composerText: String {
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            // Reserve room for the URL first: truncating the
            // joined string cut the appended link in half.
            if let urlString, !urlString.isEmpty,
               !trimmed.contains(urlString) {
                let room = max(0, PendingShareInbox.maxCharacters
                               - urlString.count - 1)
                let head = String(trimmed.prefix(room))
                return head.isEmpty ? urlString
                    : head + "\n" + urlString
            }
            return String(trimmed.prefix(
                PendingShareInbox.maxCharacters))
        }
    }

    /// Resolved once: consume() runs on every foreground,
    /// and UserDefaults(suiteName:) re-resolves the suite
    /// (and its container) on each call.
    private static let suite: UserDefaults? =
        UserDefaults(suiteName: appGroupID)

    /// Read-and-clear the pending share, if fresh. Stale or
    /// malformed payloads are dropped, never replayed.
    static let queueKey = "ml.pendingShareQueue.v1"

    static func consume(now: Date = Date()) -> Share? {
        guard let suite else { return nil }
        // Queue first (extension appends, never overwrites);
        // legacy single slot is migrated into it.
        var queue = suite.array(forKey: queueKey)?
            .compactMap { $0 as? [String: Any] } ?? []
        if let legacy = suite.dictionary(forKey: defaultsKey) {
            queue.insert(legacy, at: 0)
            suite.removeObject(forKey: defaultsKey)
        }
        guard !queue.isEmpty else { return nil }
        let payload = queue.removeFirst()
        if queue.isEmpty {
            suite.removeObject(forKey: queueKey)
        } else {
            suite.set(queue, forKey: queueKey)
        }
        let stamp = (payload["at"] as? NSNumber)?.doubleValue ?? 0
        guard stamp > 0,
              now.timeIntervalSince1970 - stamp <= maxAge,
              now.timeIntervalSince1970 - stamp >= -300 else {
            return nil
        }
        let text = String(
            ((payload["text"] as? String) ?? "")
                .prefix(maxCharacters)
        )
        var urlString = payload["url"] as? String
        if let raw = urlString {
            // Only http(s) URLs are carried into the composer;
            // anything else the extension was handed is dropped.
            let scheme = URL(string: raw)?.scheme?.lowercased()
            if scheme != "https" && scheme != "http" {
                urlString = nil
            }
        }
        let share = Share(
            text: text, urlString: urlString,
            receivedAt: Date(timeIntervalSince1970: stamp)
        )
        return share.composerText.isEmpty ? nil : share
    }
}
