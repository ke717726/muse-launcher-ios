// FeatureSystem.swift
// MuseLauncher 1.5.7 / build 49 feature pack. Deployment target iOS 17,
// verified against the iOS 17.1.2 runtime surface: no API newer than
// iOS 17 is used anywhere in this file (App Intents parts are iOS 16+).
// This file is additive only; it changes no existing type's behaviour
// until the integration hooks at the bottom of this header are wired.
//
// Contents
//   B1  Cold-start cache: account-list snapshot + ImageIO avatar
//       pre-decode + first-screen account bar view.
//   B3  External-domain lock: WKContentRuleList JSON generation +
//       compile cache, locking top-level navigation to muse.ai and
//       its subdomains.
//   B4  Appearance: four appearance themes (system / light / dark /
//       pure black) + accent colour + typography density, model +
//       UserDefaults persistence + JSON import/export + settings
//       section view.
//   B7  Request governance actor: token-bucket throttling +
//       bounded concurrency + exponential-backoff retry with jitter.
//   C4  Tracker content blocking: WKContentRuleList for known
//       tracking domains (third-party subresources only).
//   C5  App Intents: open a specific account (AppIntent +
//       AppShortcutsProvider, iOS 16+), entities backed by the B1
//       snapshot so Shortcuts never has to boot AccountStore.
//
// ---------------------------------------------------------------------
// Localisation keys (bilingual), all in Localization.swift's
// central table; FeatureL10n below is a thin wrapper.
//
//   key                              zh                        en
//   feature_appearance               外观                      Appearance
//   feature_theme                    主题                      Theme
//   feature_theme_system             跟随系统                  System
//   feature_theme_light              浅色                      Light
//   feature_theme_dark               深色                      Dark
//   feature_theme_pure_black         纯黑                      Pure Black
//   feature_accent_color             主题色                    Accent Colour
//   feature_accent_custom            自定义颜色                Custom Colour
//   feature_density                  排版密度                  Typography Density
//   feature_density_compact          紧凑                      Compact
//   feature_density_regular          标准                      Regular
//   feature_density_comfortable      宽松                      Comfortable
//   feature_appearance_export        导出外观设置              Export Appearance
//   feature_appearance_import        导入外观设置              Import Appearance
//   feature_appearance_reset         恢复默认外观              Reset Appearance
//   feature_appearance_import_failed 导入失败，文件不是有效的外观设置
//                                    Import failed: not a valid appearance file
//   feature_appearance_note          纯黑主题在深色基础上使用纯黑背景，适合 OLED 屏幕。
//                                    Pure Black uses a true-black background on top of Dark, suited to OLED screens.
//   feature_domain_lock              域名锁                    Domain Lock
//   feature_domain_lock_note         开启后网页只能在 muse.ai 及其子域名内跳转，外部链接与第三方登录页会被拦截。
//                                    When on, pages can only navigate within muse.ai and its subdomains; external links and third-party sign-in pages are blocked.
//   feature_tracker_blocking         追踪拦截                  Tracker Blocking
//   feature_tracker_blocking_note    拦截已知追踪域名的第三方脚本、图片等子资源，不影响页面跳转。
//                                    Blocks third-party scripts, images and other subresources from known tracking domains. Page navigation is unaffected.
//   feature_open_account             打开账号                  Open Account
//   feature_account_parameter        账号                      Account
//   feature_opening_account          正在打开账号              Opening account
//   feature_cold_start_accounts      账号                      Accounts
//
// App Intent titles/phrases are LocalizedStringResource literals in
// the C5 section (Shortcuts reads them from the intent metadata, not
// from L10n): "打开账号 / Open Account", phrases
// "用 \(.applicationName) 打开账号" and
// "Open an account in \(.applicationName)".
//
// ---------------------------------------------------------------------
// Integration hooks (no existing file is modified by this file):
//   1. MuseLauncherApp.init / ContentView.onAppear:
//        ContentRuleLists.prewarm()              // B3 + C4 compile
//        Task { await AvatarPredecodeCache.shared
//                   .prewarm(snapshot: ColdStartCache.load()) } // B1
//   2. AccountStore commit points (accounts / selection changed):
//        ColdStartCache.save(accounts: accounts,
//                            selectedAccountID: selectedAccountID)
//   3. ContentView root: while AccountStore is still empty but a
//      snapshot exists, show ColdStartAccountBarView; apply
//        .featureAppearance(appearanceStore.settings,
//                           systemScheme: systemColorScheme)
//      in place of / alongside .preferredColorScheme, and read
//      @Environment(\.featureDensity) for row metrics.
//   4. WebViewStore.webView(for:), after installUserScripts and
//      before the first load:
//        ContentRuleLists.applyCached(
//            to: configuration.userContentController)
//      On toggle change, re-apply to every live web view's
//      userContentController (apply(to:) async variant), then reload.
//   5. SettingsView Form: FeatureSettingsSection(
//          appearanceStore:..., language: store.languageMode,
//          onRulesChanged: { re-apply rule lists to live web views })
//   6. ContentView onAppear + scenePhase == .active:
//        if let id = PendingAccountOpen.consume() {
//            selectAccount(id)   // existing selection path
//        }
//      (C5 writes the pending id; also observe
//      PendingAccountOpen.notification for the already-foreground
//      case.)
//   7. B7 call sites: wrap avatar/probe/update fetches in
//      RequestGovernor.shared.runWithRetry { ... }.

import AppIntents
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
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
    static let maxEntries = 500

    var version: Int
    var savedAtEpoch: Double
    var selectedAccountID: UUID?
    var entries: [Entry]

    var savedAt: Date { Date(timeIntervalSince1970: savedAtEpoch) }

    func isFresh(maxAge: TimeInterval) -> Bool {
        Date().timeIntervalSince(savedAt) <= maxAge
    }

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

    /// Persist the current list. Call from AccountStore's commit
    /// points; encoding a few hundred small entries is sub-ms to a
    /// few ms, and the write is atomic (tmp + rename via .atomic).
    @discardableResult
    static func save(
        accounts: [Account], selectedAccountID: UUID?
    ) -> Bool {
        save(snapshot: AccountListSnapshot(
            accounts: accounts, selectedAccountID: selectedAccountID
        ))
    }

    @discardableResult
    static func save(snapshot: AccountListSnapshot) -> Bool {
        guard let directory = cacheDirectory, let url = snapshotURL else {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            guard data.count <= maxSnapshotBytes else { return false }
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            return false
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

    static func clear() {
        guard let url = snapshotURL else { return }
        try? FileManager.default.removeItem(at: url)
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
        data: Data, maxPixelSize: Int = defaultMaxPixelSize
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
                    group.addTask(priority: .userInitiated) {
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
        let missing = ordered.prefix(24).filter { entry in
            guard let fileName = entry.avatarImageFileName else { return false }
            return image(fileName: fileName) == nil
        }
        guard !missing.isEmpty else { return }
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

    func removeAll() {
        cache.removeAllObjects()
        version += 1
    }
}

// MARK: - B1 First-screen account bar

/// First-frame account bar rendered purely from the snapshot (plus
/// any pre-decoded avatars), shown while AccountStore is still
/// loading. Taps report the account id; the caller selects through
/// the normal path once the store is ready (or queues the id).
struct ColdStartAccountBarView: View {
    var snapshot: AccountListSnapshot
    var avatarImages: [UUID: UIImage] = [:]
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
                    .glassCapsule(
                        tint: entry.id == snapshot.selectedAccountID
                            ? entry.color.opacity(0.55) : nil,
                        interactive: true
                    )
                    .accessibilityLabel(entry.name)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private func avatarTile(_ entry: AccountListSnapshot.Entry) -> some View {
        if let image = avatarImages[entry.id] {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 28, height: 28)
                .clipShape(Circle())
        } else {
            Text(entry.avatarDisplayText)
                .font(.caption.bold())
                .foregroundColor(.white)
                .frame(width: 28, height: 28)
                .background(entry.color, in: Circle())
        }
    }
}

/// Skeleton rows for the brief window where neither the snapshot
/// nor AccountStore has anything to show.
struct ColdStartPlaceholderView: View {
    var rowCount: Int = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(0..<max(rowCount, 0), id: \.self) { _ in
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color.secondary.opacity(0.25))
                        .frame(width: 36, height: 36)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.25))
                        .frame(width: 140, height: 14)
                    Spacer()
                }
            }
        }
        .padding(16)
        .redacted(reason: .placeholder)
        .accessibilityHidden(true)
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
        guard lowered.count >= 4, lowered.count <= 253,
              lowered.contains("."),
              !lowered.hasPrefix("."), !lowered.hasSuffix("."),
              !lowered.hasPrefix("-"), !lowered.hasSuffix("-")
        else { return false }
        return lowered.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "."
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

    /// Compile (or fetch from WebKit's store / the in-memory
    /// cache) the rule list for `json`. Concurrent calls for the
    /// same identifier share one compilation.
    @MainActor
    static func compiledRuleList(
        prefix: String, json: String
    ) async throws -> WKContentRuleList {
        try await ContentRuleListCache.shared.ruleList(
            identifier: identifier(prefix: prefix, json: json), json: json
        )
    }

    /// Kick off compilation of whichever lists the current flags
    /// enable, so `applyCached` can install synchronously when a
    /// web view is created. Safe to call repeatedly.
    @MainActor
    static func prewarm() {
        Task { @MainActor in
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
            generations = [key: next]
        }
        return next
    }

    @MainActor
    static func applyCached(to controller: WKUserContentController) {
        _ = nextGeneration(for: controller)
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
    private var inFlight: [String: Task<WKContentRuleList, Error>] = [:]

    func cached(identifier: String) -> WKContentRuleList? {
        cache[identifier]
    }

    func ruleList(
        identifier: String, json: String
    ) async throws -> WKContentRuleList {
        if let cached = cache[identifier] { return cached }
        if let task = inFlight[identifier] {
            return try await task.value
        }
        let task = Task<WKContentRuleList, Error> { @MainActor in
            guard let store = WKContentRuleListStore.default() else { throw ContentRuleListError.lookupFailed }
            if let existing = try? await Self.lookUp(
                   store: store, identifier: identifier
               ) {
                return existing
            }
            return try await Self.compile(
                store: store, identifier: identifier, json: json
            )
        }
        inFlight[identifier] = task
        do {
            let list = try await task.value
            cache[identifier] = list
            inFlight[identifier] = nil
            return list
        } catch {
            inFlight[identifier] = nil
            throw error
        }
    }

    func removeAll() {
        cache.removeAll()
        // In-flight compilations finish into the void; their
        // results are simply not cached by the awaiting caller
        // path above if it has already resumed. WebKit's on-disk
        // store is left alone: identifiers are content-addressed.
        inFlight.removeAll()
    }

    private static func lookUp(
        store: WKContentRuleListStore, identifier: String
    ) async throws -> WKContentRuleList {
        try await withCheckedThrowingContinuation { continuation in
            store.lookUpContentRuleList(
                forIdentifier: identifier
            ) { list, error in
                if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(throwing: error
                        ?? ContentRuleListError.lookupFailed)
                }
            }
        }
    }

    private static func compile(
        store: WKContentRuleListStore, identifier: String, json: String
    ) async throws -> WKContentRuleList {
        try await withCheckedThrowingContinuation { continuation in
            store.compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: json
            ) { list, error in
                if let list {
                    continuation.resume(returning: list)
                } else {
                    continuation.resume(throwing: error
                        ?? ContentRuleListError.compileFailed)
                }
            }
        }
    }
}

enum ContentRuleListError: Error {
    case lookupFailed
    case compileFailed
}

// MARK: - B4 Appearance: four themes + accent + density

/// Four appearance themes. Extends the existing three-mode
/// ThemeMode with pure black (dark scheme + true-black surfaces
/// for OLED). `themeMode` bridges back for code that still reads
/// AccountStore.themeMode.
enum AppearanceTheme: String, Codable, CaseIterable, Equatable {
    case system
    case light
    case dark
    case pureBlack

    var themeMode: ThemeMode {
        switch self {
        case .system: return .system
        case .light: return .light
        case .dark, .pureBlack: return .dark
        }
    }

    init(themeMode: ThemeMode) {
        switch themeMode {
        case .system: self = .system
        case .light: self = .light
        case .dark: self = .dark
        }
    }

    /// Value for SwiftUI's preferredColorScheme (nil = follow OS).
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark, .pureBlack: return .dark
        }
    }

    func isDark(systemScheme: ColorScheme) -> Bool {
        switch self {
        case .system: return systemScheme == .dark
        case .light: return false
        case .dark, .pureBlack: return true
        }
    }

    /// Page/app background. Pure black is the only theme that
    /// overrides the system background colour.
    func backgroundColor(systemScheme: ColorScheme) -> Color {
        if self == .pureBlack { return .black }
        return Color(uiColor: .systemBackground)
    }

    /// Card/bar surface, matching LegacySurface except pure black,
    /// which lifts surfaces just off black so edges stay visible.
    func surfaceColor(systemScheme: ColorScheme) -> Color {
        if self == .pureBlack {
            return Color(red: 0.07, green: 0.07, blue: 0.07)
        }
        return LegacySurface.fill
    }

    var localizationKey: String {
        switch self {
        case .system: return "feature_theme_system"
        case .light: return "feature_theme_light"
        case .dark: return "feature_theme_dark"
        case .pureBlack: return "feature_theme_pure_black"
        }
    }
}

/// Typography / layout density. Metrics are points at the default
/// Dynamic Type size; views multiply their own font sizes by
/// `fontScale` or read the row metrics directly.
enum TypographyDensity: String, Codable, CaseIterable, Equatable {
    case compact
    case regular
    case comfortable

    var fontScale: CGFloat {
        switch self {
        case .compact: return 0.92
        case .regular: return 1.0
        case .comfortable: return 1.08
        }
    }

    var rowHeight: CGFloat {
        switch self {
        case .compact: return 44
        case .regular: return 52
        case .comfortable: return 62
        }
    }

    var rowSpacing: CGFloat {
        switch self {
        case .compact: return 6
        case .regular: return 10
        case .comfortable: return 14
        }
    }

    var avatarSize: CGFloat {
        switch self {
        case .compact: return 32
        case .regular: return 40
        case .comfortable: return 48
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .compact: return 10
        case .regular: return 14
        case .comfortable: return 18
        }
    }

    var listRowInsets: EdgeInsets {
        EdgeInsets(
            top: rowSpacing / 2, leading: horizontalPadding,
            bottom: rowSpacing / 2, trailing: horizontalPadding
        )
    }

    var localizationKey: String {
        switch self {
        case .compact: return "feature_density_compact"
        case .regular: return "feature_density_regular"
        case .comfortable: return "feature_density_comfortable"
        }
    }
}

/// B4 model. Persisted as JSON in UserDefaults and importable /
/// exportable as the same JSON. Decoding is tolerant: unknown keys
/// are ignored and missing/invalid fields fall back to defaults,
/// so a file from a newer build never bricks appearance settings.
/// The one hard failure is a non-object / non-JSON payload.
struct AppearanceSettings: Codable, Equatable {
    static let currentVersion = 1
    static let defaultAccentHex = "2563EB"
    /// Accent presets: the account palette, reused so theme colour
    /// and account colours speak the same language.
    static let accentPresets = AccountPalette.colors

    var version: Int
    var theme: AppearanceTheme
    /// Six-digit hex, no leading '#', uppercase.
    var accentColorHex: String
    var density: TypographyDensity

    init(
        theme: AppearanceTheme = .system,
        accentColorHex: String = AppearanceSettings.defaultAccentHex,
        density: TypographyDensity = .regular
    ) {
        version = Self.currentVersion
        self.theme = theme
        self.accentColorHex = Self.sanitizedHex(accentColorHex)
            ?? Self.defaultAccentHex
        self.density = density
    }

    var accentColor: Color { Color(hex: accentColorHex) }

    /// Normalise "#rrggbb" / "rrggbb" to uppercase RRGGBB, or nil
    /// if it is not exactly six hex digits.
    static func sanitizedHex(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6,
              value.allSatisfy({ $0.isHexDigit }) else { return nil }
        return value.uppercased()
    }

    mutating func sanitize() {
        version = Self.currentVersion
        accentColorHex = Self.sanitizedHex(accentColorHex)
            ?? Self.defaultAccentHex
    }

    // MARK: Codable (tolerant)

    private enum CodingKeys: String, CodingKey {
        case version, theme, accentColorHex, density
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = Self.currentVersion
        theme = (try? container.decodeIfPresent(
            String.self, forKey: .theme
        ))?.flatMap { $0 }
            .flatMap(AppearanceTheme.init(rawValue:)) ?? .system
        accentColorHex = (try? container.decodeIfPresent(
            String.self, forKey: .accentColorHex
        ))?.flatMap { $0 }
            .flatMap(Self.sanitizedHex) ?? Self.defaultAccentHex
        density = (try? container.decodeIfPresent(
            String.self, forKey: .density
        ))?.flatMap { $0 }
            .flatMap(TypographyDensity.init(rawValue:)) ?? .regular
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(theme.rawValue, forKey: .theme)
        try container.encode(accentColorHex, forKey: .accentColorHex)
        try container.encode(density.rawValue, forKey: .density)
    }

    // MARK: JSON import / export

    static let maxImportBytes = 64 * 1024

    func exportJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func exportJSONString() -> String {
        (try? exportJSON()).flatMap { String(data: $0, encoding: .utf8) }
            ?? "{}"
    }

    static func importJSON(_ data: Data) throws -> AppearanceSettings {
        guard data.count <= maxImportBytes else {
            throw AppearanceImportError.tooLarge
        }
        // Must be a JSON object; a bare array/string/number is a
        // wrong file, not "all defaults".
        guard let object = try? JSONSerialization.jsonObject(with: data),
              object is [String: Any] else {
            throw AppearanceImportError.notAnObject
        }
        var settings = try JSONDecoder().decode(
            AppearanceSettings.self, from: data
        )
        settings.sanitize()
        return settings
    }

    static func importJSONString(_ string: String) throws -> AppearanceSettings {
        try importJSON(Data(string.utf8))
    }
}

enum AppearanceImportError: Error {
    case tooLarge
    case notAnObject
}

/// Observable holder + UserDefaults persistence for B4.
/// Main-actor isolated; every change is written through.
@MainActor
final class AppearanceSettingsStore: ObservableObject {
    static let defaultsKey = "feature.appearance.v1"
    /// One shared instance: ContentView (apply) and Settings
    /// (edit) must observe the same settings, or a theme change
    /// in Settings would not reach the root view.
    static let shared = AppearanceSettingsStore()
    /// True when persisted settings existed at init; when false
    /// the integrator seeds the theme from AccountStore's
    /// existing ThemeMode once, so upgrading users keep their
    /// chosen light/dark instead of resetting to system.
    let hadPersistedSettings: Bool

    @Published private(set) var settings: AppearanceSettings

    init(defaults: UserDefaults = .standard) {
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? AppearanceSettings.importJSON(data) {
            settings = decoded
            hadPersistedSettings = true
        } else {
            settings = AppearanceSettings()
            hadPersistedSettings = false
        }
        self.defaults = defaults
    }

    private let defaults: UserDefaults

    func update(_ mutate: (inout AppearanceSettings) -> Void) {
        var next = settings
        mutate(&next)
        next.sanitize()
        guard next != settings else { return }
        settings = next
        persist()
    }

    func setTheme(_ theme: AppearanceTheme) {
        update { $0.theme = theme }
    }

    func setAccentColorHex(_ hex: String) {
        update { $0.accentColorHex = hex }
    }

    func setDensity(_ density: TypographyDensity) {
        update { $0.density = density }
    }

    func reset() {
        settings = AppearanceSettings()
        persist()
    }

    /// Replace settings from imported JSON. Throws (leaving the
    /// current settings untouched) on an invalid file.
    func importJSON(_ data: Data) throws {
        settings = try AppearanceSettings.importJSON(data)
        persist()
    }

    func exportJSONString() -> String {
        settings.exportJSONString()
    }

    private var persistWorkItem: DispatchWorkItem?

    /// Coalesced write: the custom-colour picker fires a change
    /// per drag tick, and JSON-encoding + UserDefaults-writing
    /// on every tick competed with the picker animation. The
    /// in-memory settings (and thus the UI) update immediately;
    /// only the disk write waits for a 400ms quiet window.
    private func persist() {
        persistWorkItem?.cancel()
        let snapshot = settings
        let defaults = self.defaults
        let work = DispatchWorkItem {
            if let data = try? snapshot.exportJSON() {
                defaults.set(data, forKey: Self.defaultsKey)
            }
        }
        persistWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.4, execute: work
        )
    }
}

// MARK: - B4 Environment + view modifier

private struct FeatureDensityKey: EnvironmentKey {
    static let defaultValue = TypographyDensity.regular
}

private struct FeatureAccentKey: EnvironmentKey {
    static let defaultValue = Color(hex: AppearanceSettings.defaultAccentHex)
}

extension EnvironmentValues {
    var featureDensity: TypographyDensity {
        get { self[FeatureDensityKey.self] }
        set { self[FeatureDensityKey.self] = newValue }
    }

    var featureAccent: Color {
        get { self[FeatureAccentKey.self] }
        set { self[FeatureAccentKey.self] = newValue }
    }
}

extension View {
    /// Apply B4 settings to a root view: colour scheme, tint, and
    /// the density/accent environment values. Pair with
    /// `settings.theme.backgroundColor(systemScheme:)` for the
    /// root background so pure black actually reaches the screen.
    func featureAppearance(
        _ settings: AppearanceSettings, systemScheme: ColorScheme
    ) -> some View {
        self
            .preferredColorScheme(settings.theme.preferredColorScheme)
            .tint(settings.accentColor)
            .environment(\.featureDensity, settings.density)
            .environment(\.featureAccent, settings.accentColor)
    }
}

extension Color {
    /// Six-digit hex for a SwiftUI colour (via UIColor), or nil if
    /// the colour cannot be represented in sRGB.
    var featureHex: String? {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard UIColor(self).getRed(
            &red, green: &green, blue: &blue, alpha: &alpha
        ) else { return nil }
        func byte(_ value: CGFloat) -> Int {
            min(255, max(0, Int((value * 255).rounded())))
        }
        return String(
            format: "%02X%02X%02X", byte(red), byte(green), byte(blue)
        )
    }
}

// MARK: - B4/B3/C4 Settings section

/// Drop-in Form section for SettingsView: four-theme picker,
/// accent presets + custom colour, density picker, appearance
/// JSON export (share sheet) / import (file picker) / reset, and
/// the B3 domain-lock + C4 tracker-blocking toggles.
/// `onRulesChanged` fires after a rule toggle flips so the caller
/// can re-apply rule lists to live web views and reload.
struct FeatureSettingsSection: View {
    @ObservedObject var appearanceStore: AppearanceSettingsStore
    var language: LanguageMode
    var onRulesChanged: () -> Void = {}
    /// Fires whenever the theme may have changed (picker,
    /// reset, import) so the integrator can mirror it into
    /// AccountStore.themeMode / the web-view theme.
    var onThemeChanged: (AppearanceTheme) -> Void = { _ in }

    @State private var domainLockEnabled = FeatureFlags.domainLockEnabled
    @State private var trackerBlockingEnabled =
        FeatureFlags.trackerBlockingEnabled
    @State private var showingImporter = false
    @State private var showingImportError = false

    private func t(_ key: String) -> String {
        FeatureL10n.text(key, language: language)
    }

    var body: some View {
        Group {
        Section(t("feature_appearance")) {
            Picker(t("feature_theme"), selection: themeBinding) {
                ForEach(AppearanceTheme.allCases, id: \.self) { theme in
                    Text(t(theme.localizationKey)).tag(theme)
                }
            }

            accentRow

            Picker(t("feature_density"), selection: densityBinding) {
                ForEach(TypographyDensity.allCases, id: \.self) { density in
                    Text(t(density.localizationKey)).tag(density)
                }
            }
            .pickerStyle(.segmented)

            Text(t("feature_appearance_note"))
                .font(.footnote)
                .foregroundColor(.secondary)

            ShareLink(item: appearanceStore.exportJSONString()) {
                Label(
                    t("feature_appearance_export"),
                    systemImage: "square.and.arrow.up"
                )
            }
            Button {
                showingImporter = true
            } label: {
                Label(
                    t("feature_appearance_import"),
                    systemImage: "square.and.arrow.down"
                )
            }
            Button(role: .destructive) {
                appearanceStore.reset()
                onThemeChanged(appearanceStore.settings.theme)
            } label: {
                Label(
                    t("feature_appearance_reset"),
                    systemImage: "arrow.counterclockwise"
                )
            }
        }

        Section {
            Toggle(t("feature_domain_lock"), isOn: domainLockBinding)
            Text(t("feature_domain_lock_note"))
                .font(.footnote)
                .foregroundColor(.secondary)
            Toggle(
                t("feature_tracker_blocking"),
                isOn: trackerBlockingBinding
            )
            Text(t("feature_tracker_blocking_note"))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.json]
        ) { result in
            importAppearance(result)
        }
        .alert(
            t("feature_appearance_import_failed"),
            isPresented: $showingImportError
        ) {
            Button("OK", role: .cancel) {}
        }
    }

    private var accentRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("feature_accent_color"))
            HStack(spacing: 10) {
                ForEach(AppearanceSettings.accentPresets, id: \.self) { hex in
                    Button {
                        appearanceStore.setAccentColorHex(hex)
                    } label: {
                        Circle()
                            .fill(Color(hex: hex))
                            .frame(width: 28, height: 28)
                            .overlay {
                                if appearanceStore.settings.accentColorHex == hex {
                                    Circle().strokeBorder(
                                        Color.primary, lineWidth: 2
                                    )
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(hex)
                }
                Spacer()
                ColorPicker(
                    t("feature_accent_custom"),
                    selection: accentColorBinding,
                    supportsOpacity: false
                )
                .labelsHidden()
            }
        }
    }

    private var themeBinding: Binding<AppearanceTheme> {
        Binding(
            get: { appearanceStore.settings.theme },
            set: {
                appearanceStore.setTheme($0)
                onThemeChanged($0)
            }
        )
    }

    private var densityBinding: Binding<TypographyDensity> {
        Binding(
            get: { appearanceStore.settings.density },
            set: { appearanceStore.setDensity($0) }
        )
    }

    private var accentColorBinding: Binding<Color> {
        Binding(
            get: { appearanceStore.settings.accentColor },
            set: { color in
                if let hex = color.featureHex {
                    appearanceStore.setAccentColorHex(hex)
                }
            }
        )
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

    private func importAppearance(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else {
            if case .failure = result { showingImportError = true }
            return
        }
        // Size-check first, stream with a hard cap, off-main: the
        // old Data(contentsOf:) loaded a picked file of any size
        // whole on the main actor before importJSON's 64KB cap
        // ever saw it.
        Task { @MainActor in
            let data = await Task.detached(
                priority: .userInitiated
            ) { () -> Data? in
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let limit = AppearanceSettings.maxImportBytes
                if let size = (try? url.resourceValues(
                    forKeys: [.fileSizeKey]
                ))?.fileSize, size > limit {
                    return nil
                }
                guard let handle = try? FileHandle(
                    forReadingFrom: url
                ) else { return nil }
                defer { try? handle.close() }
                var data = Data()
                while data.count <= limit {
                    let chunk: Data?
                    do {
                        chunk = try handle.read(
                            upToCount: min(
                                64 * 1024, limit + 1 - data.count
                            )
                        )
                    } catch { return nil }
                    guard let chunk, !chunk.isEmpty else { break }
                    data.append(chunk)
                }
                return data.count <= limit ? data : nil
            }.value
            guard let data else {
                showingImportError = true
                return
            }
            do {
                try appearanceStore.importJSON(data)
                onThemeChanged(appearanceStore.settings.theme)
            } catch {
                showingImportError = true
            }
        }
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

    struct Statistics: Equatable {
        var inFlight: Int
        var queued: Int
        var trackedKeys: Int
        var completed: Int
        var failed: Int
        var retried: Int
    }

    static let shared = RequestGovernor()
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
    private var completedCount = 0
    private var failedCount = 0
    private var retriedCount = 0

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

    func statistics() -> Statistics {
        Statistics(
            inFlight: inFlight,
            queued: waiters.count,
            trackedKeys: buckets.count,
            completed: completedCount,
            failed: failedCount,
            retried: retriedCount
        )
    }

    /// Run one operation under throttle + concurrency gate.
    /// `key` scopes the token bucket (e.g. per account id or per
    /// host); `cost` is tokens spent (default 1).
    func run<T: Sendable>(
        key: String = "default",
        cost: Double = 1,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquireTokens(key: key, cost: cost)
        try await acquireSlot()
        do {
            // Cancelled while queued: do not start the operation
            // just because the slot was granted first.
            try Task.checkCancellation()
            let value = try await operation()
            releaseSlot()
            completedCount += 1
            return value
        } catch {
            releaseSlot()
            failedCount += 1
            throw error
        }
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
        retryAfter: @Sendable (Error) -> TimeInterval? = { _ in nil },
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
                retriedCount += 1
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

    private func acquireTokens(key: String, cost: Double) async throws {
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
                return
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
        guard stamp > 0,
              Date().timeIntervalSince1970 - stamp <= maxAge,
              let id = UUID(uuidString: raw) else { return nil }
        return id
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        UserDefaults.standard.removeObject(forKey: stampKey)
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
    static let maxAge: TimeInterval = 3600
    static let maxCharacters = 20_000

    struct Share: Equatable {
        var text: String
        var urlString: String?
        var receivedAt: Date

        /// What goes into the composer: text plus URL, or the
        /// URL alone. Capped so a hostile share cannot wedge
        /// the composer fill script.
        var composerText: String {
            var parts: [String] = []
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if !trimmed.isEmpty { parts.append(trimmed) }
            if let urlString, !urlString.isEmpty,
               !trimmed.contains(urlString) {
                parts.append(urlString)
            }
            return String(
                parts.joined(separator: "\n")
                    .prefix(PendingShareInbox.maxCharacters)
            )
        }
    }

    private static var suite: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    /// Read-and-clear the pending share, if fresh. Stale or
    /// malformed payloads are dropped, never replayed.
    static func consume(now: Date = Date()) -> Share? {
        guard let suite,
              let payload = suite.dictionary(forKey: defaultsKey)
        else { return nil }
        suite.removeObject(forKey: defaultsKey)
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
