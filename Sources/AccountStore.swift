import Combine
import CryptoKit
import ImageIO
import Foundation
import UIKit
import WebKit

/// Owns accounts + global settings and their persistence.
///
/// Storage mirrors the reference design (FEATURES.md section 3), adapted
/// to iOS: `Application Support/accounts.json` holds an outer object whose
/// `list` value is the account array double-encoded as a JSON string, plus
/// `list_prev` (previous good list), `list_corrupt` (last damaged list),
/// `nextId`, `currentId` and the settings keys. Every write first rotates
/// the on-disk main file through three backup generations
/// (`accounts.json.bak`, `.bak.1`, `.bak.2`), then atomically replaces the
/// main file (tmp + fsync + rename). Rotation and `list_prev` updates only
/// happen when the on-disk main list is complete: an incomplete load
/// (truncated or with skipped entries) must never overwrite the last
/// complete backups. The freeze is persistent: an incomplete load
/// writes a `backupFreeze` marker into every subsequent main file and
/// rotation/`list_prev` stay frozen across launches and commits until
/// the missing accounts are provably recovered or the user explicitly
/// starts fresh, so a truncated-derived main can never rotate through
/// and replace the last complete generations. A damaged or missing
/// main file is restored from the
/// newest usable backup generation and kept aside; if every copy is
/// damaged, loading stops with an explicit error instead of silently
/// pretending to be a first run.
/// Lock-protected commit generation, readable on the IO
/// queue (file scope, not nested in the @MainActor store,
/// so its methods carry no actor isolation).
private final class AccountCommitGenerationBox:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var value = 0
    func bump() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func isLatest(_ generation: Int) -> Bool {
        current == generation
    }
}

/// One `WKWebsiteDataStore.remove` raced against a timeout
/// (69 fake-dead fix). The async-throws remove has no cap: a
/// wedged WebContent process parked the delete-account
/// cleanup task -- background task and store retain included
/// -- forever, and each of the 7 retries could do the same.
/// Resume-once box mirrors CookieService.TimeoutBox; the
/// abandoned remove may still land late, which only helps.
@MainActor
private final class DataStoreRemoveBox {
    private var resumed = false
    private let continuation: CheckedContinuation<Bool, Never>
    var work: DispatchWorkItem?
    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }
    func resume(_ value: Bool) {
        guard !resumed else { return }
        resumed = true
        work?.cancel()
        work = nil
        continuation.resume(returning: value)
    }
}

@MainActor
private func removeDataStore(
    identifier: UUID, timeout: TimeInterval
) async -> Bool {
    await withCheckedContinuation { continuation in
        let box = DataStoreRemoveBox(continuation)
        let timer = DispatchWorkItem {
            MainActor.assumeIsolated { box.resume(false) }
        }
        box.work = timer
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0, timeout), execute: timer
        )
        WKWebsiteDataStore.remove(forIdentifier: identifier) { error in
            MainActor.assumeIsolated { box.resume(error == nil) }
        }
    }
}

/// Avatar-image refresh signal, split out of AccountStore
/// (1.5.8 (69)): an async avatar decode landing used to bump a
/// @Published on the store, so every store observer -- the
/// whole ContentView tree included -- re-rendered for one
/// tile's image. Only avatar tiles (and the edit-form
/// preview) observe this; ContentView does not.
@MainActor
final class AvatarRefreshSignal: ObservableObject {
    @Published private(set) var version = 0
    func bump() { version += 1 }
}

/// Login-state signal, split out of AccountStore for the
/// same reason: a cookie-probe result for one account used
/// to publish through the store and redraw the whole root
/// view. Avatar tiles, the account list and the edit form
/// observe this directly; ContentView reacts through a tiny
/// observer view (login-prompt confirmation) instead of
/// subscribing its whole tree.
@MainActor
final class LoginStateSignal: ObservableObject {
    @Published var states: [UUID: LoginState] = [:]
}

@MainActor
final class AccountStore: ObservableObject {
    /// False until the deferred initial load lands (see
    /// init). While false the in-memory state is an empty
    /// placeholder: every commit path refuses to write, so
    /// the placeholder can never overwrite good on-disk
    /// data, and the UI shows the cold-start skeleton
    /// instead of the empty state.
    @Published private(set) var isLoaded = false
    /// F-06: beginInitialLoadIfNeeded has queued the one
    /// deferred load. Separate from isLoaded so repeated
    /// onAppear calls cannot queue it twice.
    private var initialLoadStarted = false
    let avatarRefresh = AvatarRefreshSignal()
    let loginStateSignal = LoginStateSignal()
    @Published private(set) var accounts: [Account] = [] {
        didSet {
            // O(1) id lookup for effectiveInvalidReason
            // (68 audit P2-2): rebuilt here, the single
            // funnel every accounts assignment passes
            // through (commit publish, load apply, direct
            // element mutation). Init re-seeds it because
            // didSet does not fire during init.
            cachedAccountIDSet = Set(accounts.map(\.id))
            // Legacy-migration cross-account guard (57 P1-3)
            // needs the live id set current at all times.
            CookieService.registerKnownAccountIDs(
                cachedAccountIDSet
            )
        }
    }
    private var cachedAccountIDSet: Set<UUID> = []
    @Published private(set) var selectedAccountID: UUID?
    @Published private(set) var languageMode: LanguageMode = .system
    /// 0 = off, 1 = current account only. Higher levels need background
    /// keep-alive, which iOS does not allow for web views.
    @Published private(set) var autoApproveLevel: Int = 0
    /// Forwarded to loginStateSignal (see its doc): reads
    /// and writes keep the old spelling, but publishes go
    /// to the narrow signal, not this store.
    var loginStates: [UUID: LoginState] {
        get { loginStateSignal.states }
        set { loginStateSignal.states = newValue }
    }
    /// Latest login-state probe token per account. A probe
    /// result is applied only while its token is still the
    /// account's current one, so a slow sweep/refresh started
    /// before an account switch (or before pending cookies
    /// landed) cannot overwrite a newer result with a stale
    /// loggedOut and flash the A8 prompt.
    private var loginStateProbeTokens: [UUID: UUID] = [:]
    @Published private(set) var workGroups: [WorkGroup] = [] {
        didSet {
            // Same P2-2 cache contract as accounts: group
            // lookup + member set, rebuilt on every
            // assignment, re-seeded after load in init.
            cachedGroupByID = Dictionary(
                workGroups.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            cachedGroupMemberIDs = Dictionary(
                workGroups.map { ($0.id, Set($0.memberIDs)) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }
    private var cachedGroupByID: [UUID: WorkGroup] = [:]
    private var cachedGroupMemberIDs: [UUID: Set<UUID>] = [:]
    @Published private(set) var mergedThreads: [MergedThreadRecord] = []
    @Published private(set) var taskBoardEnabled: Bool = false
    @Published var recoveryNotice: String?
    @Published private(set) var loadFailure: String?
    @Published var saveError: String?
    @Published private(set) var updateInfo: UpdateChecker.UpdateInfo?

    private var nextSeq: Int64 = 1
    private var lastUpdateCheckAt: Int64 = 0
    private var avatarCache: [String: UIImage] = [:]
    /// Avatar files known missing/undecodable: body-time lookups
    /// must not re-stat/re-read them on every render. Cleared when
    /// a file with that (content-addressed) name is written.
    /// Capped (see avatarImage): an unbounded set of file names
    /// from deleted/corrupt avatars grew for the app's lifetime.
    private var missingAvatarFiles: Set<String> = []
    /// Large avatars decoding off the main thread right now.
    private var avatarLoadsInFlight: Set<String> = []
    /// Debounce flag for the avatarRefresh bump when an
    /// async avatar load lands, so tiles showing the
    /// letter placeholder re-render with the image. The
    /// bump publishes only on the narrow signal.
    private var avatarVersionBumpScheduled: Bool = false
    /// refreshLoginStates coalescing: one cookie sweep at a
    /// time; a call landing mid-sweep queues exactly one
    /// trailing sweep instead of stacking a second full pass
    /// (onAppear + import + list-open could all fire together).
    private var loginStatesRefreshInFlight = false
    private var loginStatesRefreshQueued = false
    private var loginStatesRefreshQueuedForce = false
    /// Last probe time per account, for refreshLoginStates
    /// throttling: a full cookie-store sweep of every account
    /// on every list-open/foreground was the expensive path.
    private var lastLoginProbeAt: [UUID: Date] = [:]

    private let fileManager = FileManager.default
    /// Resolved once: this was a computed property, so every
    /// mainFileURL/avatar lookup paid a search-path query plus a
    /// createDirectory syscall -- including from view bodies.
    // nonisolated(unsafe): written once on first MainActor
    // access, read-only afterwards (68 audit P3 annotation).
    nonisolated(unsafe) private static var cachedSupportDirectory: URL?
    private var supportDirectory: URL {
        if let cached = Self.cachedSupportDirectory { return cached }
        // Never subscript the search-path array: fall back to the
        // temporary directory so a missing Application Support path
        // degrades to a usable (if ephemeral) store instead of trapping.
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        Self.cachedSupportDirectory = base
        return base
    }
    private var mainFileURL: URL { supportDirectory.appendingPathComponent("accounts.json") }
    private var backupFileURL: URL { supportDirectory.appendingPathComponent("accounts.json.bak") }
    /// Backup generations, newest first. `.bak` keeps its historic name
    /// (an older app version downgrading still finds the newest backup);
    /// `.bak.1` / `.bak.2` hold the two generations before it, so two
    /// consecutive corruptions no longer exhaust recovery.
    private var backupFileURLs: [URL] {
        [
            backupFileURL,
            supportDirectory.appendingPathComponent("accounts.json.bak.1"),
            supportDirectory.appendingPathComponent("accounts.json.bak.2")
        ]
    }

    /// Hard cap on stored accounts (AccountLimits). Loading
    /// truncates beyond this and flags the load as incomplete;
    /// committing beyond it is refused outright so the app never
    /// writes a file it would truncate on the next launch.
    /// Seq ceiling (default-name index); far above any real
    /// account count, far below Int64 overflow.
    private static let maxSeq: Int64 = 1_000_000_000

    /// Hard cap on accounts.json itself (AccountLimits),
    /// enforced on both sides: loading refuses anything larger,
    /// and commit() refuses to write anything larger (dropping
    /// list_corrupt, then list_prev, first). Without the write
    /// side the file could grow past the load cap -- list +
    /// list_prev + list_corrupt triple the account data -- and
    /// lock the app out of its own data on the next launch.

    /// File size without loading the file; nil when unknown.
    private func fileSize(at url: URL) -> Int64? {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        // int64Value (63, unified with WorkflowEngine.fileSize):
        // intValue truncates past 2GB, which could wrap an
        // oversized file under the size ceiling.
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    /// Lightweight mirror of the selected account ID. Switching
    /// accounts only updates this (plus memory) instead of rewriting
    /// all of accounts.json; at startup it wins over the file's
    /// `currentId`, which may lag behind the last switch. Every full
    /// commit re-syncs it, so the two can never disagree about a
    /// committed state (e.g. after deleting the selected account).
    private static let currentIDDefaultsKey = "currentAccountID.v2"
    nonisolated(unsafe) private static var cachedAvatarsDirectory: URL?
    private var avatarsDirectory: URL {
        if let cached = Self.cachedAvatarsDirectory { return cached }
        let dir = supportDirectory.appendingPathComponent("Avatars", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        Self.cachedAvatarsDirectory = dir
        return dir
    }

    /// Set during load() when the initial state still needs its first
    /// write; performed after init so no @Published mutation or file
    /// commit happens while @StateObject is still being constructed.
    private var needsInitialPersist = false

    /// True while the adopted state is known-incomplete (truncated /
    /// skipped entries not provably recovered, or a `backupFreeze`
    /// marker from an earlier incomplete state). While set, commit()
    /// never rotates backups and never replaces `list_prev`, and the
    /// marker is written into the new main file so the freeze
    /// survives relaunch. Cleared only by a provably complete merge
    /// at load, the user's explicit fresh start, or the user
    /// explicitly accepting the current account list as complete
    /// (acceptCurrentAccountsAndUnfreezeBackups) -- without that
    /// exit a marker whose missing entries are no longer
    /// identifiable would freeze rotation forever. Published so
    /// the recovery notice can offer that exit.
    @Published private(set) var backupRotationFrozen = false

    /// Legacy UserDefaults keys may only be removed after the
    /// migrated state has actually landed in accounts.json; until
    /// then they are the only copy. commit() clears them on its
    /// first success while this is set.
    private var pendingLegacyCleanup = false

    init() {
        // Deferred initial load (1.5.8 (69)): parsing
        // accounts.json (size-capped, happy path main file
        // only) no longer blocks App init / first frame.
        // The first frame is the cold-start skeleton fed by
        // the bounded snapshot. F-06: the load is triggered
        // by the root view's onAppear
        // (beginInitialLoadIfNeeded), not by a 50ms timer in
        // this init guessing the first frame had painted --
        // the timer could fire before the skeleton ever
        // rendered (slow first frame) and put the parse back
        // in competition with it, or needlessly delay the
        // load on a fast one. Until isLoaded flips, the
        // empty placeholder is fenced:
        // prepareCommit/flushAutoCommit/selectAccount/
        // scheduleColdStartSnapshot/refreshLoginStates all
        // refuse, so no commit, selection mirror or snapshot
        // overwrite can touch good on-disk data from the
        // placeholder state (the gate the 68 audit required
        // before moving this load). mergedThreads still
        // decodes deferred off-main as before.
    }

    /// F-06: queue the deferred initial load exactly once,
    /// on the next main-queue turn after the root view
    /// appears, so the skeleton's first frame commits
    /// before finishInitialLoad's synchronous parse runs
    /// (F-07: the parse itself is still main-thread; moving
    /// it off-main is deliberately left for an Xcode-
    /// equipped round, see README). Idempotent: later
    /// onAppear calls (sheet, foreground) are no-ops.
    func beginInitialLoadIfNeeded() {
        guard !initialLoadStarted, !isLoaded else { return }
        initialLoadStarted = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.finishInitialLoad()
            }
        }
    }

    private func finishInitialLoad() {
        guard !isLoaded else { return }
        load()
        // Seed the P2-2 caches from the loaded state
        // (didSet also fired during load; this keeps the
        // invariant explicit and covers the first-run path).
        cachedAccountIDSet = Set(accounts.map(\.id))
        cachedGroupByID = Dictionary(
            workGroups.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        cachedGroupMemberIDs = Dictionary(
            workGroups.map { ($0.id, Set($0.memberIDs)) },
            uniquingKeysWith: { first, _ in first }
        )
        CookieService.registerKnownAccountIDs(
            cachedAccountIDSet
        )
        // Real state is in: lift the placeholder fence. The
        // rest of this turn (deferred decode scheduling,
        // keychain cleanup scheduling, snapshot, first
        // persist) runs before the UI can act on the flip.
        isLoaded = true
        scheduleDeferredMergedThreadsDecode()
        // Compat cleanup (proxy feature removed in 1.5.7 (48)):
        // delete the per-account proxy passwords and the proxy
        // fingerprint key an older build stored in the Keychain,
        // and drop its health records, so no proxy secret or
        // state lingers until uninstall. Off the main actor
        // (Keychain can stall launch); a failure simply retries
        // next launch, and account deletion clears its own item
        // too. Old accounts.json proxy fields are ignored on
        // read and dropped on the next write.
        //
        // Completion markers keep this from re-running (one
        // Keychain delete per account) on every launch forever:
        // cleared account ids are recorded, so only accounts
        // never cleared here (new, restored from an old backup,
        // or a delete that failed) are retried; the fingerprint
        // key and health records get a one-shot flag.
        let defaults = UserDefaults.standard
        let clearedKey = "ml.proxyKeychainClearedAccountIDs.v1"
        let fingerprintClearedKey =
            "ml.proxyFingerprintKeyCleared.v1"
        let alreadyCleared = Set(
            (defaults.stringArray(forKey: clearedKey) ?? [])
                .compactMap(UUID.init(uuidString:))
        )
        let loadedAccountIDs = accounts.map(\.id)
        let pendingIDs = loadedAccountIDs.filter {
            !alreadyCleared.contains($0)
        }
        let fingerprintPending =
            !defaults.bool(forKey: fingerprintClearedKey)
        if fingerprintPending {
            defaults.removeObject(forKey: "ml.proxyHealth.v1")
        }
        if !pendingIDs.isEmpty || fingerprintPending {
            Task.detached(priority: .utility) {
                var cleared = alreadyCleared.intersection(
                    loadedAccountIDs
                )
                for accountID in pendingIDs {
                    if KeychainHelper.delete(
                        account: accountID.uuidString,
                        service: KeychainHelper
                            .legacyProxyPasswordService
                    ) {
                        cleared.insert(accountID)
                    }
                }
                if cleared != alreadyCleared {
                    UserDefaults.standard.set(
                        cleared.map(\.uuidString).sorted(),
                        forKey: clearedKey
                    )
                }
                if fingerprintPending,
                   KeychainHelper.delete(
                       account: "v1",
                       service: KeychainHelper
                           .legacyFingerprintKeyService
                   ) {
                    UserDefaults.standard.set(
                        true, forKey: fingerprintClearedKey
                    )
                }
            }
        }
        // B1/C5: refresh the cold-start snapshot from the
        // just-loaded state (also the upgrade path: the App
        // Intent entity query reads only this snapshot).
        // Coalesced + off-main; see scheduleColdStartSnapshot.
        scheduleColdStartSnapshot()
        if needsInitialPersist {
            needsInitialPersist = false
            // If this persist fails (or the app is killed first),
            // legacy migration keys stay in place for the next
            // launch; commit() removes them only after the new
            // file has landed.
            Task { @MainActor [weak self] in
                self?.persist()
            }
        }
    }

    var selectedAccount: Account? {
        guard let selectedAccountID else { return accounts.first }
        return accounts.first(where: { $0.id == selectedAccountID }) ?? accounts.first
    }

    /// Resolved once per launch (a system-language change needs a
    /// relaunch to take effect anyway); t() is called hundreds of
    /// times per body evaluation and must not re-read
    /// Locale.preferredLanguages each time.
    private static let systemLanguage = L10n.resolvedLanguage(.system)

    func t(_ key: String) -> String {
        L10n.text(
            key,
            language: languageMode == .system ? Self.systemLanguage : languageMode
        )
    }

    /// Explicit account-cap message (bilingual inline, same
    /// pattern as defaultAccountName): the generic save_failed
    /// left users importing past the cap staring at "imported: 0"
    /// with no idea a 500-account limit exists.
    private func accountLimitMessage(importing: Int? = nil) -> String {
        let isChinese = (languageMode == .system
            ? Self.systemLanguage : languageMode) == .zh
        if let importing {
            return isChinese
                ? "账号数量已达上限：现有 \(accounts.count) 个，本次导入 \(importing) 个，超过最多 \(AccountLimits.maxStoredAccounts) 个的限制，未导入任何账号。请先删除一些账号再重试。"
                : "Account limit reached: you have \(accounts.count) accounts and this import adds \(importing), over the maximum of \(AccountLimits.maxStoredAccounts). Nothing was imported; delete some accounts and retry."
        }
        return isChinese
            ? "账号数量已达上限（最多 \(AccountLimits.maxStoredAccounts) 个），修改未生效。请先删除一些账号再重试。"
            : "Account limit reached (maximum \(AccountLimits.maxStoredAccounts)); changes were not applied. Delete some accounts and retry."
    }

    // MARK: - Loading

    private struct LoadedState {
        var accounts: [Account]
        var selectedAccountID: UUID?
        var nextSeq: Int64
        var languageMode: LanguageMode
        var autoApproveLevel: Int
        var lastUpdateCheckAt: Int64
        var listPrev: String?
        var listCorrupt: String?
        var skippedEntries: Bool
        /// Adopted state is known to be missing account data:
        /// freeze backup rotation (see backupRotationFrozen).
        var incompleteData: Bool
        /// `backupFreeze` marker read from the file itself; kept
        /// separate so a merge can recompute incompleteness
        /// without forgetting an earlier freeze.
        var backupFreezeMarker: Bool
        /// Account IDs present in the raw list but not adopted
        /// (truncated past the cap or invalid entry). Only these
        /// may be merged back from a backup: an ID absent from
        /// the raw main list may have been deleted after the
        /// backup, and must never be resurrected by count alone.
        var missingAccountIDs: Set<UUID>
        /// Skipped entries that cannot be identified/recovered
        /// by ID (no parseable ID, or a non-identical duplicate).
        var hasUnrecoverableMissing: Bool
        /// Missing accounts were merged back from list_prev or a
        /// backup generation; the repaired main should be
        /// persisted once at startup.
        var recoveredMissingAccounts: Bool
        var workGroups: [WorkGroup]
        var mergedThreads: [MergedThreadRecord]
        var workGroupsRawFallback: String?
        var mergedThreadsRawFallback: String?
        /// Stored mergedThreads payload not yet decoded (cold
        /// start defers it; see deferredMergedThreadsRaw).
        var deferredMergedThreadsRaw: String?
        var taskBoardEnabled: Bool
    }

    private func persistLightweightCurrentID(_ id: UUID?) {
        if let id {
            UserDefaults.standard.set(id.uuidString, forKey: Self.currentIDDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.currentIDDefaultsKey)
        }
    }

    /// Startup restore of the lightweight selection. Ignored when it
    /// names no loaded account (deleted account, restored backup), in
    /// which case the file's `currentId` fallback already applied;
    /// the stale value is overwritten by the next switch or commit.
    private func applyLightweightCurrentID() {
        guard let raw = UserDefaults.standard.string(forKey: Self.currentIDDefaultsKey),
              let id = UUID(uuidString: raw),
              accounts.contains(where: { $0.id == id }) else {
            return
        }
        selectedAccountID = id
    }

    private func load() {
        if fileManager.fileExists(atPath: mainFileURL.path) {
            if var state = try? readState(from: mainFileURL) {
                // Incomplete main (truncated at the cap or entries
                // skipped): never roll the whole table back to a
                // backup merely because it holds more accounts --
                // that resurrects accounts deleted after the
                // backup and discards newer edits/settings/groups.
                // Only accounts whose IDs are provably present in
                // the raw main list but failed to parse are merged
                // back from the backup generations; main's records
                // and settings always win. Anything still missing
                // keeps backup rotation frozen (marker persisted
                // by commit) and the backups untouched, with the
                // recovery notice as the warning.
                if !state.missingAccountIDs.isEmpty {
                    mergeMissingAccountsFromBackups(into: &state)
                }
                apply(state)
                applyLightweightCurrentID()
                // New-format data is proven on disk, so any legacy
                // migration keys are stale leftovers (e.g. killed
                // between the migration write landing and cleanup).
                removeLegacyMigrationKeys()
                if state.skippedEntries || state.incompleteData {
                    recoveryNotice = backupRotationFrozen
                        ? t("backup_frozen_notice")
                        : t("recovered_notice")
                }
                if state.recoveredMissingAccounts {
                    needsInitialPersist = true
                }
                return
            }

            // Main file damaged: keep it aside, restore from backup.
            archiveCorruptFile(mainFileURL)
            if recoverFromBackups() {
                return
            }
            // Every copy damaged: stop instead of wiping sign-in data.
            loadFailure = t("load_failed_message")
            return
        }

        // Main file missing is not proof of a first run: a backup may
        // be all that survives (deleted/renamed main, interrupted
        // write). Restore it before considering migration or a fresh
        // account, either of which would eventually overwrite it.
        if backupFileURLs.contains(where: { fileManager.fileExists(atPath: $0.path) }) {
            if recoverFromBackups() {
                return
            }
            loadFailure = t("load_failed_message")
            return
        }

        if migrateFromUserDefaults() {
            applyLightweightCurrentID()
            persistLightweightCurrentID(selectedAccountID)
            return
        }
        // Genuine first run: one default account.
        let account = Account(seq: 1, name: defaultAccountName(index: 1),
                              colorHex: AccountPalette.colors[0])
        accounts = [account]
        selectedAccountID = account.id
        persistLightweightCurrentID(account.id)
        nextSeq = 2
        needsInitialPersist = true
    }

    /// Tries each backup generation newest-first. Damaged generations
    /// are archived aside (copied, never deleted) and the next one is
    /// tried. Returns false when no generation is readable.
    private func recoverFromBackups() -> Bool {
        for url in backupFileURLs where fileManager.fileExists(atPath: url.path) {
            if var state = try? readState(from: url) {
                // Same safe merge as the main path: an incomplete
                // backup generation may recover its provably
                // missing IDs from older generations, nothing more.
                if !state.missingAccountIDs.isEmpty {
                    mergeMissingAccountsFromBackups(into: &state)
                }
                apply(state)
                applyLightweightCurrentID()
                removeLegacyMigrationKeys()
                recoveryNotice = backupRotationFrozen
                    ? t("backup_frozen_notice")
                    : t("recovered_notice")
                needsInitialPersist = true
                return true
            }
            archiveCorruptFile(url)
        }
        return false
    }

    /// Merges provably-missing accounts (IDs present in the raw
    /// adopted list but not parsed) back from the backup
    /// generations, newest first. Accounts that only exist in a
    /// backup are deliberately NOT restored: without deletion
    /// tombstones they are indistinguishable from accounts the
    /// user deleted after that backup. Main's existing records,
    /// settings, groups and selection are never touched. Returns
    /// how many accounts were merged; whatever remains missing
    /// keeps the state incomplete and rotation frozen.
    @discardableResult
    private func mergeMissingAccountsFromBackups(
        into state: inout LoadedState
    ) -> Int {
        var merged = 0
        for url in backupFileURLs
        where fileManager.fileExists(atPath: url.path)
            && !state.missingAccountIDs.isEmpty
            && state.accounts.count < AccountLimits.maxStoredAccounts {
            guard let candidate = try? readState(from: url) else {
                continue
            }
            for account in candidate.accounts
            where state.missingAccountIDs.contains(account.id)
                && !state.accounts.contains(where: { $0.id == account.id }) {
                guard state.accounts.count < AccountLimits.maxStoredAccounts else {
                    break
                }
                state.accounts.append(account)
                state.missingAccountIDs.remove(account.id)
                merged += 1
            }
        }
        if merged > 0 {
            state.recoveredMissingAccounts = true
            let maxSeq = state.accounts.map(\.seq).max() ?? 0
            state.nextSeq = max(state.nextSeq, maxSeq + 1)
        }
        // A merge that provably recovered every missing account
        // (none left, nothing unrecoverable) completes the state:
        // clear the freeze marker instead of letting it keep
        // incompleteData true forever. Anything still missing
        // keeps the marker and the freeze.
        if state.missingAccountIDs.isEmpty,
           !state.hasUnrecoverableMissing {
            state.backupFreezeMarker = false
        }
        state.incompleteData = state.backupFreezeMarker
            || !state.missingAccountIDs.isEmpty
            || state.hasUnrecoverableMissing
        return merged
    }

    /// Archives damaged files and starts from an empty state. Only invoked
    /// from the explicit user action on the load-failure screen.
    func startFreshAfterCorruption() {
        // Explicit user handling of a corrupt/incomplete state:
        // this path clears the backup freeze and
        // drops list_prev/list_corrupt, so the discarded data
        // cannot be resurrected by a later fallback. Only on a
        // successful write; on failure everything (freeze,
        // prev/corrupt, failure screen) stays as it was.
        let savedPrev = pendingListPrev
        let savedCorrupt = pendingListCorrupt
        pendingListPrev = nil
        pendingListCorrupt = nil
        if commit(
            accounts: [],
            selectedID: nil,
            nextSeq: 1,
            groups: [],
            threads: [],
            clearBackupFreeze: true,
            allowLoadFailureOverwrite: true
        ) {
            loadFailure = nil
            removeLegacyMigrationKeys()
        } else {
            pendingListPrev = savedPrev
            pendingListCorrupt = savedCorrupt
        }
    }

    /// Explicit exit from a backup freeze that no merge can
    /// complete (the missing entries are no longer identifiable,
    /// e.g. a marker carried over from an earlier incomplete
    /// state whose list has since been rewritten without them).
    /// The user confirms the current account list is the complete
    /// one they want; only then is the marker cleared and backup
    /// rotation allowed to resume. Nothing is discarded: the
    /// current accounts/settings/groups are committed as-is, and
    /// list_prev is preserved by this commit (see commit()).
    /// On write failure the freeze stays (saveError is shown and
    /// the frozen notice returns next launch).
    func acceptCurrentAccountsAndUnfreezeBackups() {
        guard backupRotationFrozen else { return }
        if commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            clearBackupFreeze: true
        ) {
            recoveryNotice = nil
        }
    }

    private func apply(_ state: LoadedState) {
        accounts = state.accounts
        selectedAccountID = state.selectedAccountID
        nextSeq = state.nextSeq
        languageMode = state.languageMode
        autoApproveLevel = state.autoApproveLevel
        lastUpdateCheckAt = state.lastUpdateCheckAt
        pendingListPrev = state.listPrev
        pendingListCorrupt = state.listCorrupt
        backupRotationFrozen = state.incompleteData
        workGroups = state.workGroups
        mergedThreads = state.mergedThreads
        pendingWorkGroupsRaw = state.workGroupsRawFallback
        pendingMergedThreadsRaw = state.mergedThreadsRawFallback
        deferredMergedThreadsRaw = state.deferredMergedThreadsRaw
        taskBoardEnabled = state.taskBoardEnabled
    }

    private var pendingListPrev: String?
    private var pendingListCorrupt: String?
    /// Raw stored groups/threads payloads that did not fully
    /// decode; re-emitted verbatim by commits that do not carry
    /// an explicit candidate, so partial decode never overwrites.
    private var pendingWorkGroupsRaw: String?
    private var pendingMergedThreadsRaw: String?
    /// mergedThreads payload awaiting its deferred decode.
    /// While set, mergedThreads is empty and
    /// pendingMergedThreadsRaw holds the same raw string, so
    /// commits re-emit it verbatim; every reader that needs
    /// the records calls ensureMergedThreadsDecoded() first,
    /// and an explicit threads candidate supersedes (clears)
    /// it so the async decode can never resurrect old records
    /// over a newer candidate.
    private var deferredMergedThreadsRaw: String?

    /// Decode the deferred mergedThreads payload now, on the
    /// main actor. No-op once decoded/superseded. Called by
    /// every path that reads mergedThreads to display or to
    /// derive a candidate; the background decode scheduled at
    /// init normally lands first, making this free.
    private func ensureMergedThreadsDecoded() {
        guard let raw = deferredMergedThreadsRaw else { return }
        deferredMergedThreadsRaw = nil
        let decoded = Self.decodeMergedThreads(raw)
        mergedThreads = decoded.threads
        pendingMergedThreadsRaw = decoded.rawFallback
    }

    /// Background half of the deferred decode: parse off the
    /// main actor at utility priority, publish on the main
    /// actor only if the same payload is still deferred (a
    /// gated synchronous decode or an explicit candidate in
    /// the meantime wins and this result is dropped).
    private func scheduleDeferredMergedThreadsDecode() {
        guard let raw = deferredMergedThreadsRaw else { return }
        Task.detached(priority: .utility) { [weak self] in
            let decoded = Self.decodeMergedThreads(raw)
            await MainActor.run { [weak self] in
                guard let self,
                      self.deferredMergedThreadsRaw == raw
                else { return }
                self.deferredMergedThreadsRaw = nil
                self.mergedThreads = decoded.threads
                self.pendingMergedThreadsRaw = decoded.rawFallback
            }
        }
    }

    private func readState(from url: URL) throws -> LoadedState {
        if let size = fileSize(at: url),
           size > Int64(AccountLimits.maxAccountsFileSize) {
            throw CocoaError(.fileReadCorruptFile)
        }
        let data = try Data(contentsOf: url)
        guard data.count <= AccountLimits.maxAccountsFileSize,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let listString = root["list"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var freezeMarker = root["backupFreeze"] as? Bool ?? false
        var listCorrupt = root["list_corrupt"] as? String
        var skipped = false
        var missingAccountIDs: Set<UUID> = []
        var hasUnrecoverableMissing = false
        var recoveredMissingAccounts = false
        var loadedAccounts: [Account]

        if var parsed = parseAccountList(listString) {
            skipped = parsed.skippedEntries
            // Incomplete main list: merge back only the accounts
            // provably missing from it (IDs in the raw list that
            // failed to parse) from the previous good list. Never
            // replace the whole table with list_prev for holding
            // more accounts: that resurrects deletions and drops
            // newer edits. Main records always win.
            if !parsed.missingAccountIDs.isEmpty,
               let prev = root["list_prev"] as? String,
               let prevParsed = parseAccountList(prev) {
                for account in prevParsed.accounts
                where parsed.missingAccountIDs.contains(account.id)
                    && !parsed.accounts.contains(where: { $0.id == account.id }) {
                    guard parsed.accounts.count < AccountLimits.maxStoredAccounts else {
                        break
                    }
                    parsed.accounts.append(account)
                    parsed.missingAccountIDs.remove(account.id)
                    recoveredMissingAccounts = true
                }
            }
            loadedAccounts = parsed.accounts
            missingAccountIDs = parsed.missingAccountIDs
            hasUnrecoverableMissing = parsed.hasUnrecoverableMissing
        } else if let prev = root["list_prev"] as? String,
                  let recovered = parseAccountList(prev) {
            // Main list structurally damaged: there are no main
            // records/edits left to preserve, so the previous
            // good list is adopted whole (the one case a whole
            // rollback is safe). Its own incompleteness, if any,
            // still freezes rotation via the flags below.
            loadedAccounts = recovered.accounts
            missingAccountIDs = recovered.missingAccountIDs
            hasUnrecoverableMissing = recovered.hasUnrecoverableMissing
            listCorrupt = listString
            // Recovering at all is an anomaly worth surfacing,
            // even when the backup list itself is complete.
            skipped = true
        } else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if skipped {
            listCorrupt = listString
        }

        // Same completion rule as the backup merge: when the
        // list_prev merge provably recovered every missing
        // account, the freeze marker no longer describes this
        // state and is cleared. A marker with no merge behind
        // it (missing entries no longer identifiable) stays
        // frozen until the user explicitly accepts the current
        // list; it is never cleared by syntax alone.
        if recoveredMissingAccounts,
           missingAccountIDs.isEmpty,
           !hasUnrecoverableMissing {
            freezeMarker = false
        }

        let persistedNext = (root["nextId"] as? NSNumber)?.int64Value ?? 1
        let maxSeq = loadedAccounts.map(\.seq).max() ?? 0
        // Clamp seq space: a damaged/huge nextId must not push
        // seq toward Int64 overflow on later adds/imports.
        let nextSeq = min(
            Self.maxSeq,
            max(min(maxSeq, Self.maxSeq - 1) + 1,
                max(1, min(persistedNext, Self.maxSeq)))
        )

        var selected: UUID?
        if let current = root["currentId"] as? String,
           let uuid = UUID(uuidString: current),
           loadedAccounts.contains(where: { $0.id == uuid }) {
            selected = uuid
        } else {
            selected = loadedAccounts.first?.id
        }

        let decodedGroups = Self.decodeWorkGroups(
            root["workGroups"] as? String
        )
        // mergedThreads (up to 1000 records / 8MB) is NOT
        // decoded on the cold-start path: nothing on the first
        // frame reads it. The raw payload rides along as both
        // the deferred-decode input and the raw fallback, so
        // any commit before the decode lands re-emits it
        // verbatim instead of overwriting it with the empty
        // in-memory list (the existing raw-fallback gate).
        let rawThreads = root["mergedThreads"] as? String
        return LoadedState(
            accounts: loadedAccounts,
            selectedAccountID: selected,
            nextSeq: nextSeq,
            languageMode: LanguageMode(rawValue: root["language"] as? String ?? "") ?? .system,
            autoApproveLevel: min(1, max(0, (root["autoApproveLevel"] as? NSNumber)?.intValue ?? 0)),
            lastUpdateCheckAt: (root["lastUpdateCheckAt"] as? NSNumber)?.int64Value ?? 0,
            listPrev: root["list_prev"] as? String,
            listCorrupt: listCorrupt,
            skippedEntries: skipped,
            incompleteData: freezeMarker
                || !missingAccountIDs.isEmpty
                || hasUnrecoverableMissing,
            backupFreezeMarker: freezeMarker,
            missingAccountIDs: missingAccountIDs,
            hasUnrecoverableMissing: hasUnrecoverableMissing,
            recoveredMissingAccounts: recoveredMissingAccounts,
            workGroups: decodedGroups.groups,
            mergedThreads: [],
            workGroupsRawFallback: decodedGroups.rawFallback,
            mergedThreadsRawFallback: rawThreads,
            deferredMergedThreadsRaw: rawThreads,
            taskBoardEnabled: root["taskBoardEnabled"] as? Bool ?? false
        )
    }

    private struct ParsedAccountList {
        var accounts: [Account] = []
        var skippedEntries = false
        /// Raw IDs that were not adopted (invalid entry or past
        /// the cap); recoverable by ID from a backup.
        var missingAccountIDs: Set<UUID> = []
        /// Skipped data that cannot be identified by ID, or a
        /// non-identical duplicate whose content was dropped.
        var hasUnrecoverableMissing = false
    }

    /// Parses the double-encoded account array. Damaged entries are
    /// skipped (and flagged) instead of failing the whole list; a
    /// structurally invalid list returns nil to trigger backup
    /// recovery. Every skipped entry is accounted for: an ID that
    /// was not adopted lands in missingAccountIDs (mergeable from
    /// a backup), an exact duplicate of an adopted entry is
    /// harmless, anything else is unrecoverable missing data.
    /// Either kind of missing data freezes backup rotation.
    private func parseAccountList(_ listString: String) -> ParsedAccountList? {
        guard let data = listString.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return nil
        }
        var parsed = ParsedAccountList()
        var adoptedRawByID: [UUID: [String: Any]] = [:]
        // Bound the work a damaged/oversized file can cause at
        // launch. Truncation is an incomplete load, exactly like
        // a skipped entry: flag it so the user is told and the
        // complete backups stay frozen, not rotated away.
        if rawArray.count > AccountLimits.maxStoredAccounts {
            parsed.skippedEntries = true
        }
        for (index, entry) in rawArray.enumerated() {
            let object = entry as? [String: Any]
            let entryID = (object?["id"] as? String)
                .flatMap(UUID.init(uuidString:))
            // Accounts are only constructed within the cap;
            // entries past it are still accounted for by ID so
            // they can be merged back if room frees up.
            if index < AccountLimits.maxStoredAccounts,
               let object,
               let id = entryID,
               adoptedRawByID[id] == nil,
               let name = object["name"] as? String,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                adoptedRawByID[id] = object
                if parsed.missingAccountIDs.remove(id) != nil {
                    // An earlier invalid copy of this account was
                    // dropped; its content is unrecoverable even
                    // though the account itself was adopted.
                    parsed.hasUnrecoverableMissing = true
                }
                parsed.accounts.append(Account(
                    id: id,
                    seq: min(max((object["seq"] as? NSNumber)?.int64Value ?? 0, 0), Self.maxSeq),
                    // Clip every free-text field on load: a bloated
                    // or hostile file must not be re-serialized
                    // (times list/list_prev/list_corrupt) past the
                    // load cap by the next commit.
                    name: String(name.prefix(64)),
                    // Records written before the flag existed: infer from
                    // whether the stored name looks auto-generated.
                    nameIsCustom: object["nameCustom"] as? Bool
                        ?? !Account.isDefaultName(name),
                    identity: (object["identity"] as? String).flatMap {
                        $0.isEmpty ? nil : String($0.prefix(128))
                    },
                    avatarText: String((object["avatar"] as? String ?? "").prefix(8)),
                    avatarImageFileName: (object["avatarImage"] as? String).flatMap {
                        $0.isEmpty ? nil : ($0 as NSString).lastPathComponent
                    },
                    // Absent on older records: Account init infers
                    // custom when an image exists, auto when it does not.
                    avatarImageSource: (object["avatarImageSource"] as? String)
                        .flatMap(AvatarImageSource.init(rawValue:)),
                    autoAvatarURLHash: (object["autoAvatarURLHash"] as? String)
                        .flatMap { $0.isEmpty ? nil : String($0.prefix(128)) },
                    colorHex: Account.validatedColorHex(
                        object["colorHex"] as? String,
                        fallback: AccountPalette.colors[0]
                    ),
                    // Unknown keys in legacy records (fields
                    // of removed features, e.g. proxy) are
                    // simply not read here and drop out on the
                    // next write.
                    tags: Array((object["tags"] as? [String] ?? [])
                        .prefix(20).map { String($0.prefix(32)) })
                ))
                continue
            }
            // Skipped entry: account for what was lost.
            parsed.skippedEntries = true
            if let entryID {
                if let adoptedRaw = adoptedRawByID[entryID] {
                    // Duplicate of an adopted account: harmless
                    // only when byte-for-byte the same record;
                    // a differing copy is dropped edit data.
                    if let object,
                       NSDictionary(dictionary: object)
                           .isEqual(NSDictionary(dictionary: adoptedRaw)) {
                        continue
                    }
                    parsed.hasUnrecoverableMissing = true
                } else {
                    parsed.missingAccountIDs.insert(entryID)
                }
            } else {
                parsed.hasUnrecoverableMissing = true
            }
        }
        return parsed
    }

    /// Tolerant per-entry decoders: one damaged group/thread
    /// entry is skipped, never the whole list. When anything
    /// was skipped/truncated (or the payload is not an array at
    /// all), the raw string is returned alongside so commit can
    /// re-emit it verbatim instead of overwriting stored data
    /// with the partial decode; an explicit groups/threads
    /// candidate clears the raw fallback.
    private nonisolated static func decodeWorkGroups(
        _ raw: String?
    ) -> (groups: [WorkGroup], rawFallback: String?) {
        guard let raw else { return ([], nil) }
        guard raw.count <= 4 * 1024 * 1024,
              let data = raw.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(
                  with: data
              ) as? [Any] else {
            return ([], raw)
        }
        // Fast path: decode the whole array in one pass. The
        // per-entry re-serialize + fresh JSONDecoder per group
        // was pure overhead on the common (undamaged) payload.
        // Only within the cap, so a hostile oversized array
        // still pays only for the first 100 entries; any
        // whole-array failure falls back to the tolerant
        // per-entry decode below, preserving skip semantics.
        let wholeDecoded: [WorkGroup]? = array.count <= AccountLimits.maxWorkGroups
            ? try? JSONDecoder().decode([WorkGroup].self, from: data)
            : nil
        var groups: [WorkGroup] = []
        var seenIDs = Set<UUID>()
        var skipped = array.count > AccountLimits.maxWorkGroups
        let fallbackDecoder = JSONDecoder()
        for (index, entry) in array.prefix(AccountLimits.maxWorkGroups).enumerated() {
            var group: WorkGroup
            if let wholeDecoded {
                group = wholeDecoded[index]
            } else if let entryData = try? JSONSerialization.data(
                          withJSONObject: entry
                      ),
                      let decoded = try? fallbackDecoder.decode(
                          WorkGroup.self, from: entryData
                      ) {
                group = decoded
            } else {
                skipped = true
                continue
            }
            guard seenIDs.insert(group.id).inserted else {
                skipped = true
                continue
            }
            group.name = String(group.name.prefix(64))
            var seenMembers = Set<UUID>()
            group.memberIDs = Array(group.memberIDs.prefix(500))
                .filter { seenMembers.insert($0).inserted }
            group.colorHex = Account.validatedColorHex(
                group.colorHex,
                fallback: AccountPalette.colors[4]
            )
            group.tags = Array(
                group.tags.prefix(20).map { String($0.prefix(32)) }
            )
            groups.append(group)
        }
        return (groups, skipped ? raw : nil)
    }

    private nonisolated static func decodeMergedThreads(
        _ raw: String?
    ) -> (threads: [MergedThreadRecord], rawFallback: String?) {
        guard let raw else { return ([], nil) }
        guard raw.count <= 8 * 1024 * 1024,
              let data = raw.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(
                  with: data
              ) as? [Any] else {
            return ([], raw)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Whole-array fast path, same contract as
        // decodeWorkGroups: within-cap undamaged payloads
        // decode in one pass; anything else falls back to
        // tolerant per-entry decoding.
        let wholeDecoded: [MergedThreadRecord]? =
            array.count <= AccountLimits.maxMergedThreads
            ? try? decoder.decode(
                  [MergedThreadRecord].self, from: data
              )
            : nil
        var threads: [MergedThreadRecord] = []
        var seenIDs = Set<String>()
        var skipped = array.count > AccountLimits.maxMergedThreads
        for (index, entry) in array.prefix(AccountLimits.maxMergedThreads).enumerated() {
            var record: MergedThreadRecord
            if let wholeDecoded {
                record = wholeDecoded[index]
            } else if let entryData = try? JSONSerialization.data(
                          withJSONObject: entry
                      ),
                      let decoded = try? decoder.decode(
                          MergedThreadRecord.self, from: entryData
                      ) {
                record = decoded
            } else {
                skipped = true
                continue
            }
            guard seenIDs.insert(record.id).inserted else {
                skipped = true
                continue
            }
            record.accountName = String(record.accountName.prefix(64))
            record.title = String(record.title.prefix(200))
            record.urlString = String(record.urlString.prefix(2048))
            threads.append(record)
        }
        return (threads, skipped ? raw : nil)
    }

    private struct LegacyAccount: Codable {
        var id: UUID
        var name: String
        var colorHex: String
    }

    /// Per-entry tolerant legacy decode: one damaged entry
    /// skips only itself. Nil when there is no legacy payload;
    /// `complete` false when anything was skipped/truncated,
    /// in which case legacy keys are kept, never deleted, so
    /// the unmigrated remainder survives.
    private func decodeLegacyAccounts(
    ) -> (accounts: [LegacyAccount], complete: Bool)? {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: "accounts.v1") else {
            return nil
        }
        guard data.count <= 4 * 1024 * 1024,
              let array = try? JSONSerialization.jsonObject(
                  with: data
              ) as? [Any] else {
            return ([], false)
        }
        var result: [LegacyAccount] = []
        var seenIDs = Set<UUID>()
        var complete = array.count <= AccountLimits.maxStoredAccounts
        for entry in array.prefix(AccountLimits.maxStoredAccounts) {
            guard let entryData = try? JSONSerialization.data(
                      withJSONObject: entry
                  ),
                  let item = try? JSONDecoder().decode(
                      LegacyAccount.self, from: entryData
                  ),
                  seenIDs.insert(item.id).inserted,
                  !item.name.trimmingCharacters(
                      in: .whitespacesAndNewlines
                  ).isEmpty else {
                complete = false
                continue
            }
            result.append(item)
        }
        return (result, complete)
    }

    private func migrateFromUserDefaults() -> Bool {
        guard let legacy = decodeLegacyAccounts(),
              !legacy.accounts.isEmpty else {
            return false
        }
        accounts = legacy.accounts.enumerated().map { index, item in
            Account(
                id: item.id, seq: Int64(index + 1),
                name: String(item.name.prefix(64)),
                colorHex: Account.validatedColorHex(item.colorHex)
            )
        }
        nextSeq = Int64(legacy.accounts.count + 1)
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "selectedAccountID.v1"),
           let uuid = UUID(uuidString: saved),
           accounts.contains(where: { $0.id == uuid }) {
            selectedAccountID = uuid
        } else {
            selectedAccountID = accounts.first?.id
        }
        needsInitialPersist = true
        // Legacy keys are removed only after the migrated state
        // lands AND the migration was complete; a partial
        // migration keeps them so skipped entries are not lost.
        pendingLegacyCleanup = legacy.complete
        return true
    }

    private func removeLegacyMigrationKeys() {
        // Never delete legacy keys while unmigrated entries may
        // remain: only when every legacy account is present in
        // the current list (or there is no legacy payload).
        if let legacy = decodeLegacyAccounts() {
            let currentIDs = Set(accounts.map(\.id))
            guard legacy.complete,
                  legacy.accounts.allSatisfy({
                      currentIDs.contains($0.id)
                  }) else {
                pendingLegacyCleanup = false
                return
            }
        }
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "accounts.v1")
        defaults.removeObject(forKey: "selectedAccountID.v1")
        pendingLegacyCleanup = false
    }

    private func archiveCorruptFile(_ url: URL) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = supportDirectory.appendingPathComponent(
            "accounts.json.corrupt.\(stamp)-\(UUID().uuidString.prefix(8))"
        )
        try? fileManager.copyItem(at: url, to: destination)
        // Cap corrupt archives at the newest 3: repeated
        // corruption must not accumulate unbounded copies.
        if let names = try? fileManager.contentsOfDirectory(
            atPath: supportDirectory.path
        ) {
            let archives = names
                .filter { $0.hasPrefix("accounts.json.corrupt.") }
                .sorted(by: >)
            for name in archives.dropFirst(3) {
                try? fileManager.removeItem(
                    at: supportDirectory.appendingPathComponent(name)
                )
            }
        }
    }

    // MARK: - Persisting

    /// Value snapshot for off-main serialization. Captured on
    /// the main actor (cheap COW references), consumed on
    /// `ioQueue`: JSON encoding of accounts/groups/threads and
    /// all file IO for a commit run there, not on the main
    /// actor. The queue is serial and commit waits for its
    /// result, so ordering/consistency (and the Bool result
    /// callers depend on) are exactly as before; only the
    /// thread doing the work changed.
    private struct SerializeInput {
        var accounts: [Account]
        var selectedID: UUID?
        var nextSeq: Int64
        var languageRaw: String
        var autoApproveLevel: Int
        var taskBoardEnabled: Bool
        var lastUpdateCheckAt: Int64
        var groups: [WorkGroup]?
        var groupsRaw: String?
        var threads: [MergedThreadRecord]?
        var threadsRaw: String?
        var listCorrupt: String?
        var backupFreeze: Bool
    }

    private static let ioQueue = DispatchQueue(
        label: "muselauncher.accountstore.io", qos: .userInitiated
    )

    private nonisolated static func serializeState(
        _ input: SerializeInput,
        listPrev: String?,
        includeListPrev: Bool = true,
        includeListCorrupt: Bool = true
    ) -> (data: Data, list: String)? {
        let inner: [[String: Any]] = input.accounts.map { account in
            let entry: [String: Any] = [
                "id": account.id.uuidString,
                "seq": NSNumber(value: account.seq),
                "name": account.name,
                "nameCustom": account.nameIsCustom,
                "identity": account.identity ?? "",
                "avatar": account.avatarText,
                "avatarImage": account.avatarImageFileName ?? "",
                "avatarImageSource": account.avatarImageSource.rawValue,
                "autoAvatarURLHash": account.autoAvatarURLHash ?? "",
                "colorHex": account.colorHex,
                "tags": account.tags
            ]
            return entry
        }
        guard let innerData = try? JSONSerialization.data(withJSONObject: inner, options: [.sortedKeys]),
              let listString = String(data: innerData, encoding: .utf8) else {
            return nil
        }
        var root: [String: Any] = [
            "list": listString,
            "nextId": NSNumber(value: input.nextSeq),
            "currentId": input.selectedID?.uuidString ?? "",
            "language": input.languageRaw,
            "autoApproveLevel": NSNumber(value: input.autoApproveLevel),
            "autoApprove": input.autoApproveLevel > 0,
            "taskBoardEnabled": input.taskBoardEnabled,
            "lastUpdateCheckAt": NSNumber(value: input.lastUpdateCheckAt)
        ]
        // Groups/threads: a raw fallback (undecodable entries
        // preserved from load) is re-emitted verbatim so a
        // settings-only commit can never overwrite stored
        // groups/threads with the partial in-memory decode.
        // An encode failure fails the whole commit instead of
        // silently dropping the key (which wiped them on the
        // next load).
        if let groupsRaw = input.groupsRaw {
            root["workGroups"] = groupsRaw
        } else if let groups = input.groups {
            guard let groupsData = try? JSONEncoder().encode(groups),
                  let groupsString = String(
                      data: groupsData, encoding: .utf8
                  ) else { return nil }
            root["workGroups"] = groupsString
        }
        if let threadsRaw = input.threadsRaw {
            root["mergedThreads"] = threadsRaw
        } else if let threads = input.threads {
            let threadEncoder = JSONEncoder()
            threadEncoder.dateEncodingStrategy = .iso8601
            guard let threadsData = try? threadEncoder.encode(threads),
                  let threadsString = String(
                      data: threadsData, encoding: .utf8
                  ) else { return nil }
            root["mergedThreads"] = threadsString
        }
        if includeListPrev, let listPrev {
            root["list_prev"] = listPrev
        }
        if includeListCorrupt, let listCorrupt = input.listCorrupt {
            root["list_corrupt"] = listCorrupt
        }
        if input.backupFreeze {
            root["backupFreeze"] = true
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.sortedKeys]
        ) else { return nil }
        return (data: data, list: listString)
    }

    /// Atomic write: tmp file + fsync + rename over the destination.
    /// This fsync is the one durability point kept per commit (for
    /// the new main file): if the rename survives a power loss, the
    /// renamed content is complete, never torn or empty. The backup
    /// generation no longer pays a second one -- see
    /// installBackupGeneration. (The directory itself is not
    /// fsynced, as before: rename durability across power loss is
    /// not guaranteed either way, and the backup generations cover
    /// a rolled-back main.)
    private nonisolated static func atomicWrite(
        _ data: Data, to url: URL
    ) throws {
        let fileManager = FileManager.default
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            guard fileManager.createFile(atPath: tmp.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: tmp)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
            } catch {
                try? handle.close()
                throw error
            }
            try handle.close()
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fileManager.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: tmp)
            throw error
        }
    }

    struct CommitOutcome {
        var success: Bool
        /// Async write aborted on the IO queue because a newer
        /// commit superseded it before it wrote (see
        /// AccountCommitGenerationBox): nothing was written.
        var superseded: Bool = false
        var serializedData: Data?
        var serializedList: String?
        var droppedListCorrupt: Bool
        var droppedListPrev: Bool
        var updatedListPrev: String??
        fileprivate var cache: (size: Int, modified: Date, snapshot: DiskMainSnapshot)?
        var lastRotated: Data?
    }

    /// The commit IO core (disk snapshot read + serialize +
    /// backup rotation + atomic write), callable synchronously
    /// (manual paths: publish-on-success confirmation) or
    /// asynchronously on ioQueue (automatic paths: identity /
    /// avatar / settings / thread-scan, where blocking the
    /// main actor on fsync hitched typing and toggles).
    /// Ordering is the serial queue's either way: an async
    /// write enqueued before a manual commit lands first, and
    /// the manual write (capturing newer memory) lands after.
    private nonisolated static func performCommitIO(
        input: SerializeInput,
        mainURL: URL,
        backupURLs: [URL],
        cachedBefore: (size: Int, modified: Date, snapshot: DiskMainSnapshot)?,
        rotatedBefore: Data?,
        listPrevBefore: String?,
        frozen: Bool,
        clearBackupFreeze: Bool,
        allowLoadFailureOverwrite: Bool
    ) -> CommitOutcome {
        // P0-2: commit IO span (serialize + rotate + write).
        AppMetrics.begin("PerformCommitIO")
        defer { AppMetrics.end("PerformCommitIO") }
        let (diskMain, cacheAfterRead) = Self.diskMainSnapshot(
            mainFileURL: mainURL, cached: cachedBefore
        )
        var listPrev = listPrevBefore
        var updatedListPrev: String?? = nil
        if !frozen, !clearBackupFreeze,
           let diskMain, diskMain.isComplete {
            listPrev = diskMain.list
            updatedListPrev = diskMain.list
        }
        var droppedListCorrupt = false
        var droppedListPrev = false
        var serialized = Self.serializeState(
            input, listPrev: listPrev
        )
        if let current = serialized,
           current.data.count > AccountLimits.maxAccountsFileSize {
            droppedListCorrupt = true
            serialized = Self.serializeState(
                input, listPrev: listPrev,
                includeListCorrupt: false
            )
        }
        if let current = serialized,
           current.data.count > AccountLimits.maxAccountsFileSize {
            droppedListPrev = true
            serialized = Self.serializeState(
                input, listPrev: listPrev,
                includeListPrev: false,
                includeListCorrupt: false
            )
        }
        guard let serialized,
              serialized.data.count <= AccountLimits.maxAccountsFileSize
        else {
            return CommitOutcome(
                success: false, serializedData: nil,
                serializedList: nil,
                droppedListCorrupt: droppedListCorrupt,
                droppedListPrev: droppedListPrev,
                updatedListPrev: updatedListPrev,
                cache: cacheAfterRead,
                lastRotated: rotatedBefore
            )
        }
        var lastRotated = rotatedBefore
        do {
            if diskMain?.data != serialized.data {
                if !frozen, !allowLoadFailureOverwrite,
                   let diskMain, diskMain.isComplete {
                    lastRotated = try Self.rotateBackups(
                        replacingWith: diskMain.data,
                        mainFileURL: mainURL,
                        backupFileURLs: backupURLs,
                        lastRotatedMainData: lastRotated
                    )
                }
                try Self.atomicWrite(
                    serialized.data, to: mainURL
                )
            }
        } catch {
            return CommitOutcome(
                success: false, serializedData: nil,
                serializedList: nil,
                droppedListCorrupt: droppedListCorrupt,
                droppedListPrev: droppedListPrev,
                updatedListPrev: updatedListPrev,
                cache: cacheAfterRead,
                lastRotated: lastRotated
            )
        }
        var cache = cacheAfterRead
        if let stat = Self.diskMainStat(mainFileURL: mainURL),
           stat.size == serialized.data.count {
            cache = (
                size: stat.size, modified: stat.modified,
                snapshot: DiskMainSnapshot(
                    data: serialized.data,
                    list: serialized.list, isComplete: true
                )
            )
        } else {
            cache = nil
        }
        return CommitOutcome(
            success: true,
            serializedData: serialized.data,
            serializedList: serialized.list,
            droppedListCorrupt: droppedListCorrupt,
            droppedListPrev: droppedListPrev,
            updatedListPrev: updatedListPrev,
            cache: cache,
            lastRotated: lastRotated
        )
    }

    /// Bumped by every commit (sync or async flush). An async
    /// outcome whose generation was superseded must not
    /// publish its cache/listPrev over the newer commit's.
    /// Lock-protected and readable ON the IO queue: an async
    /// candidate/flush checks it immediately before writing,
    /// so a write superseded while queued (a manual edit or
    /// a second import landed meanwhile) never writes its
    /// stale candidate over newer state -- the old code wrote
    /// first and checked divergence after, so killing the app
    /// in that window left the stale import on disk with the
    /// interleaved edit lost.
    private let commitGenerationBox = AccountCommitGenerationBox()
    private var commitGeneration: Int { commitGenerationBox.current }
    private var pendingAutoCommit: Task<Void, Never>?
    /// Replaced avatar files awaiting a successful write that
    /// no longer references them before deletion.
    private var pendingAvatarCleanups: [String] = []
    /// Per-account auto-avatar generation: each applyAutoAvatar
    /// call (and each manual avatar change) bumps it, so a
    /// slow older fetch landing after a newer one -- or after
    /// the user picked/restored/removed an avatar -- cannot
    /// overwrite the newer state with a stale image.
    private var autoAvatarGenerations: [UUID: Int] = [:]

    /// Coalesced asynchronous commit for automatic paths.
    /// The change is already published to memory by the
    /// caller; this only persists. The flush captures memory
    /// at fire time (never a stale candidate, so it cannot
    /// resurrect a deleted account), and any manual commit in
    /// the meantime serializes the same state and cancels it.
    /// Trade-off, automatic data only (detected identity,
    /// auto avatar, settings, scan records -- all
    /// rediscoverable/re-settable): killing the app inside
    /// the window loses the last change; a failed write sets
    /// saveError and the next commit retries current memory.
    /// Bumped per scheduleAutoCommit so an async candidate
    /// commit (import) only cancels the coalesced commit
    /// that existed at its capture, never one scheduled
    /// during its IO window carrying newer memory.
    private var autoCommitGeneration = 0

    private func scheduleAutoCommit(delayNanoseconds: UInt64) {
        autoCommitGeneration += 1
        pendingAutoCommit?.cancel()
        pendingAutoCommit = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.pendingAutoCommit = nil
            self.flushAutoCommit()
        }
    }

    private func flushAutoCommit() {
        guard isLoaded, loadFailure == nil,
              accounts.count <= AccountLimits.maxStoredAccounts else {
            return
        }
        let frozen = backupRotationFrozen
        let input = SerializeInput(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            languageRaw: languageMode.rawValue,
            autoApproveLevel: autoApproveLevel,
            taskBoardEnabled: taskBoardEnabled,
            lastUpdateCheckAt: lastUpdateCheckAt,
            groups: pendingWorkGroupsRaw == nil ? workGroups : nil,
            groupsRaw: pendingWorkGroupsRaw,
            threads: pendingMergedThreadsRaw == nil
                ? mergedThreads : nil,
            threadsRaw: pendingMergedThreadsRaw,
            listCorrupt: pendingListCorrupt,
            backupFreeze: frozen
        )
        let generation = commitGenerationBox.bump()
        let generationBox = commitGenerationBox
        let mainURL = mainFileURL
        let backupURLs = backupFileURLs
        let cachedBefore = cachedDiskMain
        let rotatedBefore = lastRotatedMainData
        let listPrevBefore = pendingListPrev
        let selectedAtCapture = selectedAccountID
        // Capture-time fences: work scheduled AFTER this
        // capture (a thread-scan flush, an avatar cleanup for
        // a switch this write does not carry) must not be
        // cancelled/drained by this write's outcome -- the
        // scan records would never persist, and the avatar
        // file the on-disk main still references would be
        // deleted under it.
        let threadScanGenerationAtCapture = threadScanCommitGeneration
        let avatarCleanupCountAtCapture = pendingAvatarCleanups.count
        Self.ioQueue.async { [weak self] in
            // Superseded while queued: writing this captured
            // memory now would roll disk back over the newer
            // commit. The newer commit captured current memory
            // (including this flush's change) or schedules its
            // own flush, so aborting loses nothing.
            guard generationBox.isLatest(generation) else {
                return
            }
            let outcome = Self.performCommitIO(
                input: input,
                mainURL: mainURL,
                backupURLs: backupURLs,
                cachedBefore: cachedBefore,
                rotatedBefore: rotatedBefore,
                listPrevBefore: listPrevBefore,
                frozen: frozen,
                clearBackupFreeze: false,
                allowLoadFailureOverwrite: false
            )
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.applyAutoCommitOutcome(
                        outcome,
                        generation: generation,
                        selectedAtCapture: selectedAtCapture,
                        threadScanGenerationAtCapture:
                            threadScanGenerationAtCapture,
                        avatarCleanupCountAtCapture:
                            avatarCleanupCountAtCapture
                    )
                }
            }
        }
    }

    private func applyAutoCommitOutcome(
        _ outcome: CommitOutcome,
        generation: Int,
        selectedAtCapture: UUID?,
        threadScanGenerationAtCapture: Int,
        avatarCleanupCountAtCapture: Int
    ) {
        // Superseded by a newer commit: its outcome owns the
        // caches and the disk state; publish nothing stale.
        guard generation == commitGeneration else { return }
        if let updatedListPrev = outcome.updatedListPrev {
            pendingListPrev = updatedListPrev
        }
        cachedDiskMain = outcome.cache
        lastRotatedMainData = outcome.lastRotated
        guard outcome.success else {
            saveError = t("save_failed")
            return
        }
        if outcome.droppedListCorrupt {
            pendingListCorrupt = nil
        }
        if outcome.droppedListPrev {
            pendingListPrev = nil
        }
        // Only mirror the selection this write actually
        // carried; if the user switched during the write, the
        // lightweight override already holds the newer pick.
        if selectedAccountID == selectedAtCapture {
            persistLightweightCurrentID(selectedAtCapture)
        }
        if pendingLegacyCleanup {
            removeLegacyMigrationKeys()
        }
        // Only the flush that already existed at capture is
        // made redundant by this write; one scheduled during
        // the IO carries records this write never saw.
        if threadScanCommitGeneration
            == threadScanGenerationAtCapture {
            pendingThreadScanCommit?.cancel()
            pendingThreadScanCommit = nil
        }
        scheduleColdStartSnapshot()
        drainAvatarCleanups(limit: avatarCleanupCountAtCapture)
    }

    /// Deletes replaced avatar files no account references.
    /// `limit` bounds the drain to the cleanups that existed
    /// when the just-landed write was captured; later
    /// cleanups wait for a write that carries their switch.
    private func drainAvatarCleanups(limit: Int? = nil) {
        let count = min(limit ?? pendingAvatarCleanups.count,
                        pendingAvatarCleanups.count)
        guard count > 0 else { return }
        let pending = Array(pendingAvatarCleanups.prefix(count))
        pendingAvatarCleanups.removeFirst(count)
        for fileName in pending
        where !accounts.contains(where: {
            $0.avatarImageFileName == fileName
        }) {
            deleteAvatarImage(fileName: fileName)
        }
    }

    /// Persists a candidate state. The on-disk main file is rotated
    /// through the backup generations first, so a failed candidate never
    /// becomes the backup. Rotation (and the `list_prev` update) is
    /// skipped when the on-disk main list is missing or incomplete, so a
    /// truncated/damaged load can never overwrite the last complete
    /// backups. While backupRotationFrozen is set the skip is
    /// unconditional and the freeze marker is written into the new
    /// main: the first commit after a truncated load produces a
    /// syntactically complete but still incomplete main, and without
    /// the persistent marker the second/third commits would rotate
    /// that truncated-derived state through every generation.
    /// `clearBackupFreeze` is only for the user's explicit fresh
    /// start or explicit acceptance of the current list as
    /// complete. `allowLoadFailureOverwrite` is narrower still:
    /// only the explicit fresh start from the load-failure
    /// screen. While `loadFailure` is set the in-memory state is
    /// an empty placeholder, not user data, so every other
    /// commit — automatic persists included (update-check
    /// timestamp, settings, thread records) — is refused before
    /// touching disk: it must never overwrite the damaged main
    /// file with the empty state or rotate that empty state
    /// through the backup generations, destroying the copies
    /// recovery (or manual salvage) still depends on. The
    /// refusal is silent: an automatic persist behind the error
    /// screen must not pop a save-error alert over it.
    /// Returns false (and publishes an error) without changing
    /// the in-memory state when writing fails.
    /// Validated, captured commit ready for IO. Split from
    /// commit() (68 audit P2-4) so the import path can await
    /// the same IO off the main actor instead of blocking it
    /// in ioQueue.sync, with identical validation, publish-
    /// on-success and fail-without-change semantics.
    private struct PreparedCommit {
        var input: SerializeInput
        var generation: Int
        var frozen: Bool
        var candidateAccounts: [Account]
        var selectedID: UUID?
        var candidateNextSeq: Int64
        var candidateGroups: [WorkGroup]?
        var candidateThreads: [MergedThreadRecord]?
        var candidateTaskBoard: Bool?
        var clearBackupFreeze: Bool
        var allowLoadFailureOverwrite: Bool
        var mainURL: URL
        var backupURLs: [URL]
        var cachedBefore: (size: Int, modified: Date, snapshot: DiskMainSnapshot)?
        var rotatedBefore: Data?
        var listPrevBefore: String?
        var threadScanGenerationAtCapture: Int
        var autoCommitGenerationAtCapture: Int
        var avatarCleanupCountAtCapture: Int
    }

    private func prepareCommit(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        groups candidateGroups: [WorkGroup]? = nil,
        threads candidateThreads: [MergedThreadRecord]? = nil,
        taskBoard candidateTaskBoard: Bool? = nil,
        clearBackupFreeze: Bool = false,
        allowLoadFailureOverwrite: Bool = false
    ) -> PreparedCommit? {
        // Placeholder fence (see init): no commit of any
        // kind -- manual, async candidate, fresh-start --
        // may write before the real state has loaded.
        guard isLoaded else { return nil }
        if loadFailure != nil, !allowLoadFailureOverwrite {
            return nil
        }
        // Strict write validation. The count cap mirrors the load cap:
        // writing more would silently truncate on the next launch.
        guard candidateAccounts.count <= AccountLimits.maxStoredAccounts else {
            saveError = accountLimitMessage()
            return nil
        }
        // Group/thread candidates obey the same caps decode
        // truncates at; writing past them loses the tail on
        // next load. And while a raw fallback exists the
        // in-memory list is a truncated/partial decode: a
        // candidate derived from it must never overwrite the
        // raw payload (that permanently deletes the unseen
        // tail). Refuse loudly; raw stays on disk verbatim.
        if let candidateGroups {
            guard candidateGroups.count <= AccountLimits.maxWorkGroups,
                  pendingWorkGroupsRaw == nil else {
                saveError = t("save_failed")
                return nil
            }
        }
        if let candidateThreads {
            guard candidateThreads.count <= AccountLimits.maxMergedThreads,
                  pendingMergedThreadsRaw == nil else {
                saveError = t("save_failed")
                return nil
            }
        }
        var seen = Set<UUID>()
        for account in candidateAccounts {
            guard seen.insert(account.id).inserted,
                  !account.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                saveError = t("save_failed")
                return nil
            }
        }
        // The previous good list becomes list_prev in this same write,
        // but only when the on-disk main list is complete. Otherwise
        // (truncated/damaged/missing main, e.g. the first write after
        // recovering from a backup) the existing list_prev is preserved
        // untouched instead of being replaced by an incomplete list.
        let frozen = backupRotationFrozen && !clearBackupFreeze
        // Capture value inputs, then run snapshot-read +
        // serialize + rotation + atomic write on the serial IO
        // queue (off the main actor).
        let input = SerializeInput(
            accounts: candidateAccounts,
            selectedID: selectedID,
            nextSeq: candidateNextSeq,
            languageRaw: languageMode.rawValue,
            autoApproveLevel: autoApproveLevel,
            taskBoardEnabled: candidateTaskBoard ?? taskBoardEnabled,
            lastUpdateCheckAt: lastUpdateCheckAt,
            groups: candidateGroups
                ?? (pendingWorkGroupsRaw == nil ? workGroups : nil),
            groupsRaw: candidateGroups == nil
                ? pendingWorkGroupsRaw : nil,
            threads: candidateThreads
                ?? (pendingMergedThreadsRaw == nil
                    ? mergedThreads : nil),
            threadsRaw: candidateThreads == nil
                ? pendingMergedThreadsRaw : nil,
            listCorrupt: pendingListCorrupt,
            backupFreeze: frozen
        )
        let generation = commitGenerationBox.bump()
        return PreparedCommit(
            input: input,
            generation: generation,
            frozen: frozen,
            candidateAccounts: candidateAccounts,
            selectedID: selectedID,
            candidateNextSeq: candidateNextSeq,
            candidateGroups: candidateGroups,
            candidateThreads: candidateThreads,
            candidateTaskBoard: candidateTaskBoard,
            clearBackupFreeze: clearBackupFreeze,
            allowLoadFailureOverwrite: allowLoadFailureOverwrite,
            mainURL: mainFileURL,
            backupURLs: backupFileURLs,
            cachedBefore: cachedDiskMain,
            rotatedBefore: lastRotatedMainData,
            listPrevBefore: pendingListPrev,
            threadScanGenerationAtCapture: threadScanCommitGeneration,
            autoCommitGenerationAtCapture: autoCommitGeneration,
            avatarCleanupCountAtCapture: pendingAvatarCleanups.count
        )
    }

    /// Publish a finished commit IO outcome. `fenced` is the
    /// async (import) path: memory may have moved during the
    /// IO window, so cache/listPrev/freeze publish only while
    /// this commit is still the latest generation, and the
    /// debounced flushes/cleanups are only drained up to
    /// their capture-time fences (same contract as
    /// flushAutoCommit). The sync path has no window and
    /// keeps the original unfenced behaviour exactly.
    @discardableResult
    private func applyCommitOutcome(
        _ outcome: CommitOutcome,
        _ prepared: PreparedCommit,
        fenced: Bool
    ) -> Bool {
        let isLatest = prepared.generation == commitGeneration
        if !fenced || isLatest {
            if let updatedListPrev = outcome.updatedListPrev {
                pendingListPrev = updatedListPrev
            }
            cachedDiskMain = outcome.cache
            lastRotatedMainData = outcome.lastRotated
        }
        guard outcome.success else {
            saveError = t("save_failed")
            return false
        }
        let droppedListCorrupt = outcome.droppedListCorrupt
        let droppedListPrev = outcome.droppedListPrev
        if prepared.candidateGroups != nil {
            pendingWorkGroupsRaw = nil
        }
        if prepared.candidateThreads != nil {
            pendingMergedThreadsRaw = nil
            deferredMergedThreadsRaw = nil
        }
        // Publish only real changes: a settings-only persist used
        // to fire objectWillChange half a dozen times with equal
        // values, re-rendering every observer (ContentView, the
        // open sheet, every avatar) per assignment.
        if accounts != prepared.candidateAccounts {
            accounts = prepared.candidateAccounts
        }
        if selectedAccountID != prepared.selectedID {
            selectedAccountID = prepared.selectedID
        }
        nextSeq = prepared.candidateNextSeq
        if let candidateGroups = prepared.candidateGroups,
           workGroups != candidateGroups {
            workGroups = candidateGroups
        }
        if let candidateThreads = prepared.candidateThreads,
           mergedThreads != candidateThreads {
            mergedThreads = candidateThreads
        }
        if let candidateTaskBoard = prepared.candidateTaskBoard,
           taskBoardEnabled != candidateTaskBoard {
            taskBoardEnabled = candidateTaskBoard
        }
        if (!fenced || isLatest),
           backupRotationFrozen != prepared.frozen {
            backupRotationFrozen = prepared.frozen
        }
        // Disk-snapshot cache was updated from the IO outcome
        // above (stat taken on the IO queue after the write).
        if !fenced || isLatest {
            if droppedListCorrupt {
                pendingListCorrupt = nil
            }
            if droppedListPrev {
                pendingListPrev = nil
            }
        }
        // The full write just landed with this selection as
        // `currentId`; mirror it so the lightweight startup override
        // cannot resurrect a pre-commit selection.
        persistLightweightCurrentID(prepared.selectedID)
        // Migrated state is now proven on disk; the legacy keys
        // may finally be removed (never before this point).
        if pendingLegacyCleanup {
            removeLegacyMigrationKeys()
        }
        // This write already serialized the mergedThreads at
        // capture (or a candidateThreads derived from /
        // superseding it), so a debounced scan flush that
        // already existed then would only rewrite identical
        // bytes. Cancel it; on commit failure the pending
        // flush stays scheduled and retries. Fenced: a flush
        // scheduled during the IO window carries records
        // this write never saw and must survive.
        if !fenced
            || threadScanCommitGeneration
                == prepared.threadScanGenerationAtCapture {
            pendingThreadScanCommit?.cancel()
            pendingThreadScanCommit = nil
        }
        // Same for a coalesced automatic commit (settings /
        // identity / avatar): this write already serialized
        // the memory those paths had published at capture.
        if !fenced
            || autoCommitGeneration
                == prepared.autoCommitGenerationAtCapture {
            pendingAutoCommit?.cancel()
            pendingAutoCommit = nil
        }
        if fenced {
            drainAvatarCleanups(
                limit: prepared.avatarCleanupCountAtCapture
            )
        } else {
            drainAvatarCleanups()
        }
        // B1/C5 snapshot follows every successful commit
        // (coalesced, off-main; settings/thread-scan commits
        // collapse into the same pending write).
        scheduleColdStartSnapshot(
            accounts: prepared.candidateAccounts,
            selectedID: prepared.selectedID
        )
        return true
    }

    @discardableResult
    private func commit(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        groups candidateGroups: [WorkGroup]? = nil,
        threads candidateThreads: [MergedThreadRecord]? = nil,
        taskBoard candidateTaskBoard: Bool? = nil,
        clearBackupFreeze: Bool = false,
        allowLoadFailureOverwrite: Bool = false
    ) -> Bool {
        guard let prepared = prepareCommit(
            accounts: candidateAccounts,
            selectedID: selectedID,
            nextSeq: candidateNextSeq,
            groups: candidateGroups,
            threads: candidateThreads,
            taskBoard: candidateTaskBoard,
            clearBackupFreeze: clearBackupFreeze,
            allowLoadFailureOverwrite: allowLoadFailureOverwrite
        ) else { return false }
        // commit still waits for the outcome, so publish-on-
        // success / fail-without-change semantics and commit
        // ordering are unchanged for synchronous callers.
        let outcome: CommitOutcome = Self.ioQueue.sync {
            Self.performCommitIO(
                input: prepared.input,
                mainURL: prepared.mainURL,
                backupURLs: prepared.backupURLs,
                cachedBefore: prepared.cachedBefore,
                rotatedBefore: prepared.rotatedBefore,
                listPrevBefore: prepared.listPrevBefore,
                frozen: prepared.frozen,
                clearBackupFreeze: prepared.clearBackupFreeze,
                allowLoadFailureOverwrite:
                    prepared.allowLoadFailureOverwrite
            )
        }
        return applyCommitOutcome(outcome, prepared, fenced: false)
    }

    enum AsyncCommitResult {
        case success
        case failed
        /// Memory (accounts/selection/nextSeq) changed while
        /// the IO ran: nothing was published, the caller
        /// rebases its candidate onto current memory and
        /// retries, so an interleaved edit is never
        /// overwritten or resurrected by the stale candidate.
        case diverged
    }

    /// Candidate commit that suspends instead of blocking the
    /// main actor in ioQueue.sync (import path, P2-4). The
    /// candidate must be derived from the `base*` snapshot;
    /// any divergence from it at apply time returns
    /// `.diverged` without publishing. IO ordering is the
    /// serial queue's, exactly as the sync path.
    private func commitAsyncCandidate(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        baseAccounts: [Account],
        baseSelectedID: UUID?,
        baseNextSeq: Int64
    ) async -> AsyncCommitResult {
        // Divergence check BEFORE any write: memory must still
        // be the base this candidate was derived from.
        guard accounts == baseAccounts,
              selectedAccountID == baseSelectedID,
              nextSeq == baseNextSeq else {
            return .diverged
        }
        guard let prepared = prepareCommit(
            accounts: candidateAccounts,
            selectedID: selectedID,
            nextSeq: candidateNextSeq
        ) else { return .failed }
        let generationBox = commitGenerationBox
        let outcome: CommitOutcome =
            await withCheckedContinuation { continuation in
                Self.ioQueue.async {
                    // Fence on the IO queue, immediately before
                    // writing: if a newer commit was prepared
                    // while this write queued, this candidate is
                    // stale -- do not write it at all. The
                    // caller rebases onto current memory and
                    // retries. (A write already in flight when
                    // the newer commit prepares is followed on
                    // this serial queue by that commit's write,
                    // exactly like two sync commits.)
                    guard generationBox.isLatest(
                        prepared.generation
                    ) else {
                        continuation.resume(returning: CommitOutcome(
                            success: false,
                            superseded: true,
                            serializedData: nil,
                            serializedList: nil,
                            droppedListCorrupt: false,
                            droppedListPrev: false,
                            updatedListPrev: nil,
                            cache: prepared.cachedBefore,
                            lastRotated: prepared.rotatedBefore
                        ))
                        return
                    }
                    continuation.resume(returning: Self.performCommitIO(
                        input: prepared.input,
                        mainURL: prepared.mainURL,
                        backupURLs: prepared.backupURLs,
                        cachedBefore: prepared.cachedBefore,
                        rotatedBefore: prepared.rotatedBefore,
                        listPrevBefore: prepared.listPrevBefore,
                        frozen: prepared.frozen,
                        clearBackupFreeze: prepared.clearBackupFreeze,
                        allowLoadFailureOverwrite:
                            prepared.allowLoadFailureOverwrite
                    ))
                }
            }
        if outcome.superseded {
            return .diverged
        }
        guard accounts == baseAccounts,
              selectedAccountID == baseSelectedID,
              nextSeq == baseNextSeq else {
            // Diverged after the write started (selection-only
            // or memory-only change; any commit-bearing edit
            // either superseded us pre-write above or writes
            // after us on the serial queue): publish nothing
            // from the stale
            // candidate. The disk caches still describe this
            // write while it is the latest generation (a
            // memory-only change has not written yet); a
            // superseding commit owns them otherwise.
            if prepared.generation == commitGeneration {
                if let updatedListPrev = outcome.updatedListPrev {
                    pendingListPrev = updatedListPrev
                }
                cachedDiskMain = outcome.cache
                lastRotatedMainData = outcome.lastRotated
            }
            return .diverged
        }
        return applyCommitOutcome(outcome, prepared, fenced: true)
            ? .success : .failed
    }

    private var coldSnapshotWorkItem: DispatchWorkItem?
    /// Bumped on every schedule (P2-10): a detached save
    /// already running when a newer snapshot is scheduled
    /// cannot be cancelled by cancelling the work item,
    /// and its atomic write could land AFTER the newer
    /// save, resurrecting stale accounts at cold start.
    /// The generation is checked inside ColdStartCache's
    /// serial queue, so only the latest generation writes.
    private var coldSnapshotGeneration = 0

    /// B1: persist the account-list snapshot for cold start /
    /// App Intents. Never synchronous in commit: snapshot
    /// construction, encoding and the atomic write all happen
    /// off the main actor after a 500ms quiet window, and
    /// bursts (multi-delete, thread scans, settings) collapse
    /// into one write of the latest state. Only the account
    /// array (a COW reference) and the selected id are
    /// captured on the main actor.
    func scheduleColdStartSnapshot(
        accounts snapshotAccounts: [Account]? = nil,
        selectedID: UUID?? = nil
    ) {
        // Never overwrite the good snapshot with the empty
        // placeholder state (see init).
        guard isLoaded else { return }
        let capturedAccounts = snapshotAccounts ?? accounts
        let capturedSelectedID = selectedID ?? selectedAccountID
        coldSnapshotGeneration += 1
        let generation = coldSnapshotGeneration
        coldSnapshotWorkItem?.cancel()
        let work = DispatchWorkItem {
            Task.detached(priority: .utility) {
                ColdStartCache.save(
                    snapshot: AccountListSnapshot(
                        accounts: capturedAccounts,
                        selectedAccountID: capturedSelectedID
                    ),
                    generation: generation
                )
            }
        }
        coldSnapshotWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.5, execute: work
        )
    }

    /// The main file as it currently sits on disk, plus whether its
    /// account list would load completely (no truncation, no skipped
    /// entries). Nil when the file is missing or structurally unreadable.
    fileprivate struct DiskMainSnapshot {
        var data: Data
        var list: String
        var isComplete: Bool
    }

    /// Last snapshot read/written, keyed by the file's size+mtime.
    /// commit() runs on the main actor for every settings toggle;
    /// re-reading and double-parsing accounts.json each time was
    /// pure hitch. A size or mtime change (external edit, restore)
    /// misses the cache and re-reads exactly as before.
    private var cachedDiskMain: (size: Int, modified: Date, snapshot: DiskMainSnapshot)?

    private nonisolated static func diskMainStat(
        mainFileURL: URL
    ) -> (size: Int, modified: Date)? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: mainFileURL.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue,
              let modified = attributes?[.modificationDate] as? Date else {
            return nil
        }
        return (size: size, modified: modified)
    }

    /// Off-main disk snapshot read. Returns the snapshot and the
    /// cache entry to store back on the main actor (nil clears).
    private nonisolated static func diskMainSnapshot(
        mainFileURL: URL,
        cached: (size: Int, modified: Date, snapshot: DiskMainSnapshot)?
    ) -> (
        snapshot: DiskMainSnapshot?,
        cache: (size: Int, modified: Date, snapshot: DiskMainSnapshot)?
    ) {
        let stat = diskMainStat(mainFileURL: mainFileURL)
        if let stat, stat.size > AccountLimits.maxAccountsFileSize {
            return (nil, cached)
        }
        if let stat, let cached,
           cached.size == stat.size, cached.modified == stat.modified {
            return (cached.snapshot, cached)
        }
        guard let data = try? Data(contentsOf: mainFileURL),
              data.count <= AccountLimits.maxAccountsFileSize,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["list"] as? String else {
            return (nil, nil)
        }
        let snapshot = DiskMainSnapshot(
            data: data,
            list: list,
            isComplete: accountListIsComplete(list)
        )
        if let stat, stat.size == data.count {
            return (snapshot, (size: stat.size, modified: stat.modified, snapshot: snapshot))
        }
        return (snapshot, cached)
    }

    /// Lightweight completeness mirror of `parseAccountList`'s entry
    /// validity (valid unique ID, non-empty name, within the cap)
    /// without constructing accounts or touching the Keychain. Keep
    /// the two in sync: a list this calls complete must parse with
    /// `skipped == false`, and vice versa.
    private nonisolated static func accountListIsComplete(_ listString: String) -> Bool {
        guard let data = listString.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any],
              rawArray.count <= AccountLimits.maxStoredAccounts else {
            return false
        }
        var seenIDs = Set<UUID>()
        for entry in rawArray {
            guard let object = entry as? [String: Any],
                  let idString = object["id"] as? String,
                  let id = UUID(uuidString: idString),
                  seenIDs.insert(id).inserted,
                  let name = object["name"] as? String,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
        }
        return true
    }

    /// Shifts backup generations one step older (`.bak` -> `.bak.1` ->
    /// `.bak.2`, dropping the oldest) and installs the previous disk
    /// main as the new `.bak`. A generation whose predecessor is
    /// missing is kept rather than deleted, so gaps never destroy the
    /// oldest surviving copy. Throws before the main file is touched
    /// if any step fails; generations already shifted remain valid
    /// files, just one step older.
    /// Disk-main bytes last rotated into `.bak` this launch.
    private var lastRotatedMainData: Data?

    /// Off-main backup rotation; returns the new
    /// lastRotatedMainData value for the caller to store back.
    private nonisolated static func rotateBackups(
        replacingWith diskMainData: Data,
        mainFileURL: URL,
        backupFileURLs: [URL],
        lastRotatedMainData: Data?
    ) throws -> Data? {
        let fileManager = FileManager.default
        guard let backupFileURL = backupFileURLs.first else {
            return lastRotatedMainData
        }
        if lastRotatedMainData == diskMainData,
           fileManager.fileExists(atPath: backupFileURL.path) {
            return lastRotatedMainData
        }
        for index in stride(from: backupFileURLs.count - 1, through: 1, by: -1) {
            let source = backupFileURLs[index - 1]
            let destination = backupFileURLs[index]
            guard fileManager.fileExists(atPath: source.path) else { continue }
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: source, to: destination)
        }
        try installBackupGeneration(
            diskMainData: diskMainData,
            mainFileURL: mainFileURL,
            backupFileURL: backupFileURL
        )
        return diskMainData
    }

    /// Installs the current disk main as the new `.bak` by
    /// hard-link (see git history for the durability argument);
    /// falls back to a copy-write when linking is impossible.
    private nonisolated static func installBackupGeneration(
        diskMainData: Data,
        mainFileURL: URL,
        backupFileURL: URL
    ) throws {
        let fileManager = FileManager.default
        let tmp = backupFileURL.appendingPathExtension(
            "tmp-\(UUID().uuidString.prefix(8))"
        )
        do {
            try fileManager.linkItem(at: mainFileURL, to: tmp)
        } catch {
            try? fileManager.removeItem(at: tmp)
            try atomicWrite(diskMainData, to: backupFileURL)
            return
        }
        do {
            if fileManager.fileExists(atPath: backupFileURL.path) {
                _ = try fileManager.replaceItemAt(backupFileURL, withItemAt: tmp)
            } else {
                try fileManager.moveItem(at: tmp, to: backupFileURL)
            }
        } catch {
            try? fileManager.removeItem(at: tmp)
            throw error
        }
    }

    @discardableResult
    private func persist() -> Bool {
        commit(accounts: accounts, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    // MARK: - Account mutations

    func selectAccount(id: UUID) {
        guard isLoaded,
              accounts.contains(where: { $0.id == id }),
              selectedAccountID != id else { return }
        // Lightweight persistence only: the account list is unchanged,
        // so a full accounts.json rewrite (serialize + .bak rotation +
        // fsync) per switch is wasted main-thread work. Startup
        // prefers this value over the file's possibly stale
        // `currentId`, and the next commit re-syncs both. Worst case
        // (defaults not yet flushed at a crash) the previous
        // selection is restored; no account data is at risk.
        selectedAccountID = id
        persistLightweightCurrentID(id)
        scheduleColdStartSnapshot()
    }

    @discardableResult
    func addAccount(draft: AccountDraft) -> Account? {
        // Empty name field = automatic: default name for storage, the
        // detected email/phone takes over the display after sign-in.
        let customName = draft.trimmedName
        var account = Account(
            seq: nextSeq,
            name: customName.isEmpty
                ? defaultAccountName(index: Int(nextSeq))
                : customName,
            nameIsCustom: !customName.isEmpty,
            avatarText: String(draft.avatarText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2)),
            colorHex: draft.colorHex,
            tags: draft.parsedTags
        )
        if let imageData = draft.newAvatarImageData {
            guard let savedName = saveAvatarImage(
                data: imageData,
                accountID: account.id,
                extension: draft.newAvatarImageExtension
            ) else {
                // Never report success without the image the
                // user picked (56 audit P2-19).
                saveError = t("save_failed")
                return nil
            }
            account.avatarImageFileName = savedName
            account.avatarImageSource = .custom
            account.autoAvatarURLHash = nil
        }
        var candidate = accounts
        candidate.append(account)
        guard commit(accounts: candidate, selectedID: account.id, nextSeq: min(nextSeq + 1, Self.maxSeq)) else {
            if let fileName = account.avatarImageFileName,
               !accounts.contains(where: {
                   $0.avatarImageFileName == fileName
               }) {
                deleteAvatarImage(fileName: fileName)
            }
            return nil
        }
        return account
    }

    @discardableResult
    func updateAccount(draft: AccountDraft) -> Bool {
        guard let id = draft.id,
              let index = accounts.firstIndex(where: { $0.id == id }) else {
            return false
        }
        var candidate = accounts
        var account = candidate[index]
        // Empty name field restores automatic display (detected
        // identity, else default name); a typed name is user-chosen
        // and is never overwritten by identity detection.
        if draft.trimmedName.isEmpty {
            account.name = defaultAccountName(index: Int(account.seq))
            account.nameIsCustom = false
        } else {
            account.name = draft.trimmedName
            account.nameIsCustom = true
        }
        account.avatarText = String(
            draft.avatarText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2)
        )
        account.colorHex = draft.colorHex
        account.tags = draft.parsedTags
        var newFileName: String?
        if draft.newAvatarImageData != nil
            || draft.restoreAutoAvatar || draft.removeAvatarImage {
            // Manual avatar change supersedes any in-flight
            // automatic fetch for this account.
            autoAvatarGenerations[id] =
                (autoAvatarGenerations[id] ?? 0) + 1
        }
        if let imageData = draft.newAvatarImageData {
            guard let savedName = saveAvatarImage(
                data: imageData,
                accountID: id,
                extension: draft.newAvatarImageExtension
            ) else {
                // Save failed: keep the old avatar (clearing
                // the name here deleted the old file below).
                saveError = t("save_failed")
                return false
            }
            newFileName = savedName
            account.avatarImageFileName = newFileName
            account.avatarImageSource = .custom
            account.autoAvatarURLHash = nil
        } else if draft.restoreAutoAvatar {
            // Back to automatic: drop the custom image and forget
            // the last fetched URL so the next probe refetches even
            // if the Muse avatar URL is unchanged.
            account.avatarImageFileName = nil
            account.avatarImageSource = .auto
            account.autoAvatarURLHash = nil
        } else if draft.removeAvatarImage {
            // Explicit removal keeps the letter tile: mark custom
            // with no image so automatic fetching stays off until
            // the user restores the automatic avatar.
            account.avatarImageFileName = nil
            account.avatarImageSource = .custom
            account.autoAvatarURLHash = nil
        }
        candidate[index] = account

        guard commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq) else {
            // Avatar names are content-addressed per
            // account (P2-11): re-picking the same image
            // yields the file the account already
            // references, and deleting it on commit
            // failure would break the still-current
            // avatar. Only delete a file no live account
            // references.
            if let newFileName,
               !accounts.contains(where: {
                   $0.avatarImageFileName == newFileName
               }) {
                deleteAvatarImage(fileName: newFileName)
            }
            return false
        }
        // Clean up the replaced/removed image only after a successful save.
        if let old = draft.existingAvatarImageFileName, old != account.avatarImageFileName {
            deleteAvatarImage(fileName: old)
        }
        return true
    }

    /// True only when the deletion commit landed. Callers must
    /// not clear per-account feature data before this succeeds:
    /// a failed commit leaves the account alive, and its drafts/
    /// bookmarks/quota would already be gone.
    @discardableResult
    func deleteAccount(id: UUID) -> Bool {
        ensureMergedThreadsDecoded()
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let removed = accounts[index]
        var candidate = accounts
        candidate.remove(at: index)
        let newSelection = selectedAccountID == id ? candidate.first?.id : selectedAccountID
        // Keep the group (its threads become visibly invalid) unless it
        // has no members left at all.
        let candidateGroups = workGroups.compactMap { group -> WorkGroup? in
            var updated = group
            updated.memberIDs.removeAll { $0 == id }
            return updated.memberIDs.isEmpty ? nil : updated
        }
        let candidateThreads = mergedThreads.map { record -> MergedThreadRecord in
            guard record.accountID == id else { return record }
            var updated = record
            updated.invalidReason = .accountDeleted
            return updated
        }
        guard commit(
            accounts: candidate,
            selectedID: newSelection,
            nextSeq: nextSeq,
            // Raw fallback present: omit candidates (commit
            // would refuse them) so account deletion still
            // proceeds and the raw group/thread payload is
            // preserved verbatim instead of truncated-overwritten.
            groups: pendingWorkGroupsRaw == nil ? candidateGroups : nil,
            threads: pendingMergedThreadsRaw == nil ? candidateThreads : nil
        ) else {
            return false
        }
        // Tombstone first: any in-flight cookie migration for
        // this account must now abort without touching the
        // store mapping or resurrecting a deleted store.
        CookieService.markAccountDeleted(id)
        CredentialService.forgetKeychainQueue(accountID: id)
        lastLoginProbeAt.removeValue(forKey: id)
        loginStates.removeValue(forKey: id)
        loginStateProbeTokens.removeValue(forKey: id)
        // Surface credential-cleanup failures instead of
        // silently leaving session cookies in the Keychain
        // for a deleted account. Compat: the legacy
        // proxy-password item an older build may have
        // stored for this account is cleared too -- off
        // the main thread with a 15 s cap, never a
        // synchronous SecItemDelete in deleteAccount.
        if let fileName = removed.avatarImageFileName {
            deleteAvatarImage(fileName: fileName)
        }
        // One unified cleanup under a shared 15 s
        // deadline: pending-cookie clear (per-account
        // chain, so an in-flight restore/apply cannot
        // resurrect the copy), legacy Keychain delete,
        // and data-store removal (first attempt on
        // CookieService's serial copy chain, then direct
        // retries while WebKit still holds the store --
        // that release race is what the old fixed 500 ms
        // delay papered over). The three run concurrently
        // so one wedged leg cannot starve the others;
        // an outer 15 s race guarantees saveError lands
        // and the background task ends even if a chain
        // wait outlives the deadline (the inner work may
        // still finish -- the tombstone makes continuing
        // safe, and the residual-data warning already
        // shown is not retracted).
        let liveIDs = Set(candidate.map(\.id))
        let saveFailedMessage = t("save_failed")
        let residualMessage = (languageMode == .system
            ? Self.systemLanguage : languageMode) == .zh
            ? "账号已删除，但其网页数据清理失败，残留数据可能仍在设备上。"
            : "The account was deleted, but its web data could not be removed and may remain on this device."
        Task { @MainActor [weak self] in
            var backgroundTask = UIApplication.shared
                .beginBackgroundTask(
                    withName: "delete-account-data-store"
                )
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(
                        backgroundTask
                    )
                    backgroundTask = .invalid
                }
            }
            let cleanupDeadline = Date()
                .addingTimeInterval(15)
            // Outer race at deadline + 1 s grace: legs
            // bounded by the 15 s deadline get to report
            // their real result instead of racing the
            // fallback at the same instant and showing a
            // false residual-data warning.
            let finished = await CredentialService
                .withDeadline(16, fallback: false) {
                    // Compat: an account an older build
                    // left on a rotated store identifier
                    // has data in both stores; remove
                    // both, then the legacy mapping and
                    // cache record.
                    let rawLegacyID = CookieService
                        .legacyIdentifier(for: id)
                    // A legacy mapping pointing at
                    // another LIVE account's id is
                    // corrupt: that store is the other
                    // account's session. Refuse to delete
                    // it; only the bogus mapping is
                    // cleared (68 audit P1-1).
                    let legacyID = rawLegacyID.flatMap {
                        legacy in
                        legacy != id
                            && liveIDs.contains(legacy)
                            ? nil : legacy
                    }
                    CookieService.clearLegacyIdentifier(
                        for: id
                    )
                    UserDefaults.standard.removeObject(
                        forKey: "ml.networkCacheClearedFingerprint.\(id.uuidString)"
                    )
                    let pendingTask = Task { @MainActor in
                        await CredentialService
                            .clearPendingCookies(for: id)
                    }
                    let legacyTask = Task { @MainActor in
                        await CredentialService.withDeadline(
                            CredentialService.keychainDeadline,
                            fallback: false
                        ) {
                            await Task.detached(
                                priority: .userInitiated
                            ) {
                                KeychainHelper.delete(
                                    account: id.uuidString,
                                    service: KeychainHelper
                                        .legacyProxyPasswordService
                                )
                            }.value
                        }
                    }
                    let storesTask = Task { @MainActor in
                        var removed = await CookieService
                            .removeStoresAfterPendingCopies(
                                identifiers: legacyID.map {
                                    $0 != id ? [id, $0] : [id]
                                } ?? [id],
                                deadline: cleanupDeadline
                            )
                        for attempt in 0..<7 where !removed {
                            let remaining = cleanupDeadline
                                .timeIntervalSinceNow
                            guard remaining > 0 else { break }
                            removed = await removeDataStore(
                                identifier: id,
                                timeout: remaining
                            )
                            if removed, let legacyID,
                               legacyID != id {
                                let legacyRemaining =
                                    cleanupDeadline
                                        .timeIntervalSinceNow
                                // No `await` on the RHS of `&&`:
                                // it is an autoclosure and cannot
                                // suspend. Keep the short-circuit
                                // by branching instead.
                                if legacyRemaining > 0 {
                                    removed = await removeDataStore(
                                        identifier: legacyID,
                                        timeout: legacyRemaining
                                    )
                                } else {
                                    removed = false
                                }
                            }
                            if !removed, attempt < 6 {
                                let pause = min(
                                    0.25,
                                    cleanupDeadline
                                        .timeIntervalSinceNow
                                )
                                guard pause > 0 else { break }
                                try? await Task.sleep(
                                    nanoseconds: UInt64(
                                        pause * 1_000_000_000
                                    )
                                )
                            }
                        }
                        return removed
                    }
                    let pendingCleared = await pendingTask.value
                    let legacyCleared = await legacyTask.value
                    let storesRemoved = await storesTask.value
                    if let self, self.saveError == nil {
                        if !storesRemoved {
                            self.saveError = residualMessage
                        } else if !pendingCleared
                                    || !legacyCleared {
                            self.saveError = saveFailedMessage
                        }
                    }
                    return pendingCleared && legacyCleared
                        && storesRemoved
                }
            if !finished, let self, self.saveError == nil {
                self.saveError = residualMessage
            }
        }
        return true
    }

    @discardableResult
    func moveAccounts(fromOffsets: IndexSet, toOffset: Int) -> Bool {
        // Array.move traps on out-of-range offsets/destination;
        // the view's offsets index a rendered snapshot that a
        // concurrent delete/import may have shrunk since.
        guard !fromOffsets.isEmpty,
              fromOffsets.allSatisfy({
                  $0 >= 0 && $0 < accounts.count
              }),
              toOffset >= 0, toOffset <= accounts.count
        else { return false }
        var candidate = accounts
        candidate.move(fromOffsets: fromOffsets, toOffset: toOffset)
        return commit(
            accounts: candidate,
            selectedID: selectedAccountID,
            nextSeq: nextSeq
        )
    }

    /// Appends imported accounts with fresh IDs; never overwrites existing
    /// accounts and keeps the current selection (unless the list was empty).
    /// Async (68 audit P2-4): avatar files are written in one
    /// detached batch and the commit suspends on the IO queue,
    /// so importing up to 200 accounts with avatars no longer
    /// blocks the main actor on file writes + fsync. Failure
    /// semantics unchanged: all-or-nothing -- a failed commit
    /// deletes every avatar file written and imports nothing.
    /// Memory may move during the awaits (the UI stays live);
    /// the candidate is built from current memory after the
    /// avatar batch, and a divergence during the commit IO
    /// rebases + retries instead of overwriting the edit.
    func importAccounts(
        _ imported: [CredentialService.ImportedAccount]
    ) async -> [Account] {
        // Pre-check the account cap before writing any avatar:
        // without it an over-cap import did all
        // that work, failed at commit with a generic save error,
        // and the UI reported "imported: 0" with no mention of
        // the 500-account limit. All-or-nothing, as before.
        let effectiveImportCount = min(imported.count, 200)
        guard accounts.count + effectiveImportCount
                <= AccountLimits.maxStoredAccounts else {
            saveError = accountLimitMessage(importing: effectiveImportCount)
            return []
        }
        var created: [Account] = []
        // (index into created, data, extension) per avatar.
        var avatarJobs: [(index: Int, accountID: UUID, data: Data, ext: String)] = []
        // Default-generated names embed the seq; seqs are only
        // allocated at commit time (below), so remember which
        // names must be regenerated with the real seq.
        var defaultNamedIndexes: Set<Int> = []

        for item in imported.prefix(200) {
            // Archive names/tags may be far larger than the local
            // caps (validator allows 1024/100x256); clip to local
            // limits so imports cannot bloat accounts.json toward
            // its load cap. An empty archive name gets a default
            // instead of failing the whole import at commit.
            let trimmedArchiveName = item.archive.name
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let importedName = trimmedArchiveName.isEmpty
                ? defaultAccountName(index: Int(nextSeq) + created.count)
                : String(trimmedArchiveName.prefix(16))
            if trimmedArchiveName.isEmpty {
                defaultNamedIndexes.insert(created.count)
            }
            let account = Account(
                seq: nextSeq,
                name: importedName,
                // A default-looking archive name stays automatic so the
                // detected identity can take over the display; anything
                // else counts as user-chosen on the source device.
                nameIsCustom: !Account.isDefaultName(importedName),
                avatarText: String(item.archive.avatar.prefix(2)),
                colorHex: AccountPalette.colors[(accounts.count + created.count) % AccountPalette.colors.count],
                tags: Array(item.archive.tags.prefix(20).map {
                    String($0.prefix(32))
                })
            )
            if let imageData = item.avatarImageData, imageData.count <= 5 * 1024 * 1024 {
                let ext = item.archive.avatarExtension
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    .lowercased()
                avatarJobs.append((
                    index: created.count,
                    accountID: account.id,
                    data: imageData,
                    ext: ext.isEmpty ? "jpg" : ext
                ))
            }
            created.append(account)
        }

        // Avatar write batch off the main actor: up to 200
        // content-addressed files (SHA256 + atomic write each)
        // used to run synchronously in the import tap turn.
        var writtenFiles: [String] = []
        if !avatarJobs.isEmpty {
            let directory = avatarsDirectory
            let jobs = avatarJobs
            let results = await Task.detached(
                priority: .userInitiated
            ) {
                jobs.map { job in
                    (index: job.index, fileName: Self.saveAvatarImageFile(
                        data: job.data,
                        accountID: job.accountID,
                        extension: job.ext,
                        directory: directory
                    ))
                }
            }.value
            // All-or-nothing (P2-11): a failed avatar write
            // aborts the import instead of silently importing
            // that account without its chosen avatar.
            if results.contains(where: { $0.fileName == nil }) {
                for result in results {
                    if let fileName = result.fileName {
                        deleteAvatarImage(fileName: fileName)
                    }
                }
                saveError = t("save_failed")
                return []
            }
            for result in results {
                guard let fileName = result.fileName else { continue }
                missingAvatarFiles.remove(fileName)
                created[result.index].avatarImageFileName = fileName
                // Imported images are user-chosen on the source
                // device; automatic fetching must not replace
                // them (restore-auto in the edit sheet opts back).
                created[result.index].avatarImageSource = .custom
                writtenFiles.append(fileName)
            }
        }

        // Commit with rebase: build the candidate from the
        // memory that is current now (accounts may have been
        // added/deleted during the avatar batch), allocate
        // seqs from the current nextSeq, and retry on the
        // rare divergence during the commit IO window.
        var attempts = 0
        while true {
            attempts += 1
            guard accounts.count + created.count
                    <= AccountLimits.maxStoredAccounts else {
                saveError = accountLimitMessage(
                    importing: created.count
                )
                writtenFiles.forEach { deleteAvatarImage(fileName: $0) }
                return []
            }
            var seq = nextSeq
            for index in created.indices {
                created[index].seq = seq
                if defaultNamedIndexes.contains(index) {
                    created[index].name = defaultAccountName(
                        index: Int(seq)
                    )
                    created[index].nameIsCustom = false
                }
                seq = min(seq + 1, Self.maxSeq)
            }
            let baseAccounts = accounts
            let baseSelectedID = selectedAccountID
            let baseNextSeq = nextSeq
            let selection = selectedAccountID ?? created.first?.id
            let result = await commitAsyncCandidate(
                accounts: baseAccounts + created,
                selectedID: selection,
                nextSeq: seq,
                baseAccounts: baseAccounts,
                baseSelectedID: baseSelectedID,
                baseNextSeq: baseNextSeq
            )
            switch result {
            case .success:
                return created
            case .failed:
                writtenFiles.forEach { deleteAvatarImage(fileName: $0) }
                return []
            case .diverged:
                if attempts < 3 { continue }
                // Repeatedly diverged: the last IO may have
                // landed the import on disk while memory
                // moved on. Re-commit current memory (without
                // the import) so disk and the reported
                // failure agree, then clean up avatars.
                let compensation = await commitAsyncCandidate(
                    accounts: accounts,
                    selectedID: selectedAccountID,
                    nextSeq: nextSeq,
                    baseAccounts: accounts,
                    baseSelectedID: selectedAccountID,
                    baseNextSeq: nextSeq
                )
                saveError = t("save_failed")
                // Only delete avatars once disk is confirmed
                // to hold the non-import state (P2-11); if the
                // compensation did not land, disk may still
                // reference these files -- orphaned files are
                // reclaimable, dangling references are not.
                if case .success = compensation {
                    writtenFiles.forEach {
                        deleteAvatarImage(fileName: $0)
                    }
                }
                return []
            }
        }
    }

    // MARK: - Work groups

    var ungroupedAccounts: [Account] {
        let grouped = Set(workGroups.flatMap(\.memberIDs))
        return accounts.filter { !grouped.contains($0.id) }
    }

    func group(forAccountID accountID: UUID) -> WorkGroup? {
        workGroups.first { $0.memberIDs.contains(accountID) }
    }

    func members(of group: WorkGroup) -> [Account] {
        // Dictionary lookup, not a linear scan per member: this is
        // called from view bodies (list rows, group header).
        let byID = Dictionary(
            accounts.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return group.memberIDs.compactMap { byID[$0] }
    }

    @discardableResult
    func createGroup(draft: WorkGroupDraft) -> WorkGroup? {
        guard workGroups.count < AccountLimits.maxWorkGroups else {
            saveError = t("save_failed")
            return nil
        }
        guard draft.isValid(isNew: true) else { return nil }
        let alreadyGrouped = Set(workGroups.flatMap(\.memberIDs))
        let memberIDs = accounts.map(\.id).filter {
            draft.memberIDs.contains($0) && !alreadyGrouped.contains($0)
        }
        guard memberIDs.count >= 2 else {
            saveError = t("group_member_conflict")
            return nil
        }
        let group = WorkGroup(
            name: draft.trimmedName,
            memberIDs: memberIDs,
            colorHex: draft.colorHex,
            tags: draft.parsedTags
        )
        guard commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            groups: workGroups + [group]
        ) else {
            return nil
        }
        return group
    }

    @discardableResult
    func updateGroup(draft: WorkGroupDraft) -> Bool {
        ensureMergedThreadsDecoded()
        guard let groupID = draft.id,
              let index = workGroups.firstIndex(where: { $0.id == groupID }),
              draft.isValid(isNew: false) else {
            return false
        }
        let otherGrouped = Set(
            workGroups.filter { $0.id != groupID }.flatMap(\.memberIDs)
        )
        let memberIDs = accounts.map(\.id).filter {
            draft.memberIDs.contains($0) && !otherGrouped.contains($0)
        }
        guard !memberIDs.isEmpty else {
            saveError = t("group_member_conflict")
            return false
        }
        let oldMembers = Set(workGroups[index].memberIDs)
        let newMembers = Set(memberIDs)
        var candidateGroups = workGroups
        candidateGroups[index].name = draft.trimmedName
        candidateGroups[index].memberIDs = memberIDs
        candidateGroups[index].colorHex = draft.colorHex
        candidateGroups[index].tags = draft.parsedTags
        let candidateThreads = mergedThreads.map { record -> MergedThreadRecord in
            guard record.groupID == groupID else { return record }
            var updated = record
            if oldMembers.contains(record.accountID),
               !newMembers.contains(record.accountID),
               accounts.contains(where: { $0.id == record.accountID }) {
                updated.invalidReason = .memberRemoved
            } else if newMembers.contains(record.accountID),
                      updated.invalidReason == .memberRemoved {
                updated.invalidReason = nil
            }
            return updated
        }
        return commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            groups: candidateGroups,
            threads: candidateThreads
        )
    }

    func deleteGroup(id: UUID) {
        ensureMergedThreadsDecoded()
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            groups: workGroups.filter { $0.id != id },
            threads: mergedThreads.filter { $0.groupID != id }
        )
    }

    /// Re-adds a removed member (one-click recovery for invalid threads).
    @discardableResult
    func rejoinGroup(groupID: UUID, accountID: UUID) -> Bool {
        guard let group = workGroups.first(where: { $0.id == groupID }),
              accounts.contains(where: { $0.id == accountID }),
              self.group(forAccountID: accountID) == nil else {
            return false
        }
        var draft = WorkGroupDraft(group: group)
        draft.memberIDs.insert(accountID)
        return updateGroup(draft: draft)
    }

    // MARK: - Merged thread registry

    func threads(for groupID: UUID) -> [MergedThreadRecord] {
        ensureMergedThreadsDecoded()
        return mergedThreads
            .filter { $0.groupID == groupID }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    /// Stored invalid reason wins; signed-out is derived live so it
    /// clears itself after the user signs in again.
    func effectiveInvalidReason(for record: MergedThreadRecord) -> ThreadInvalidReason? {
        if let stored = record.invalidReason {
            return stored
        }
        // O(1) cache lookups (P2-2): this runs per record
        // per WorkGroupDetailView body evaluation; the old
        // linear scans were O(records x accounts + records
        // x groups x members) on the main actor.
        guard cachedAccountIDSet.contains(record.accountID) else {
            return .accountDeleted
        }
        guard cachedGroupByID[record.groupID] != nil,
              cachedGroupMemberIDs[record.groupID]?
                  .contains(record.accountID) == true else {
            return .memberRemoved
        }
        if loginStates[record.accountID] == .loggedOut {
            return .accountLoggedOut
        }
        return nil
    }

    /// Debounced persistence for scanned thread records. A group
    /// scan calls recordScannedThreads once per member per pass
    /// (two passes), and committing each call meant 2 x members
    /// full serialize + backup-rotation + fsync cycles on the main
    /// actor for what is rediscoverable cache data. Records now
    /// publish to memory immediately (the sheet updates live) and
    /// persist in one batched commit after a quiet window that
    /// spans the caller's inter-pass sleep; any other successful
    /// commit in the meantime already serializes the current
    /// mergedThreads and cancels the pending flush (see commit).
    /// Trade-off: killing the app inside the window loses only
    /// these scan records, which the next scan rediscovers; no
    /// account/settings data rides on this path.
    private var pendingThreadScanCommit: Task<Void, Never>?
    /// Bumped on every thread-scan flush scheduling, so an
    /// async commit outcome can tell whether the pending
    /// flush predates its capture (redundant) or postdates
    /// it (carries records the write never saw).
    private var threadScanCommitGeneration = 0
    private static let threadScanCommitDelayNanoseconds: UInt64 = 5_000_000_000
    /// `lastSeenAt` only drives sort order, the per-group cap and
    /// a short-style date label, so refreshing it on every scan
    /// made every rescan a guaranteed commit even when nothing
    /// else changed. It now refreshes at most hourly per record
    /// (or whenever another field changes and a commit is due
    /// anyway); an unchanged rescan inside the hour is a no-op.
    private static let threadLastSeenRefreshInterval: TimeInterval = 60 * 60

    func recordScannedThreads(
        groupID: UUID,
        account: Account,
        scanned: [ScannedThread],
        pageNotFound: Bool,
        currentURLString: String?
    ) {
        // Account must exist and be a member of this
        // group (P2-15): a stale scan for a removed
        // member / deleted account must not record
        // threads under a group it no longer belongs to.
        guard accounts.contains(where: { $0.id == account.id }),
              let group = workGroups.first(where: {
                  $0.id == groupID
              }),
              group.memberIDs.contains(account.id)
        else { return }
        ensureMergedThreadsDecoded()
        var candidate = mergedThreads
        let now = Date()
        for item in scanned.prefix(25) {
            let normalized = MergedThreadRecord.normalizedURLString(item.urlString)
            guard let url = URL(string: normalized), URLPolicy.isMuseHost(url.host) else {
                continue
            }
            let recordID = MergedThreadRecord.makeID(
                accountID: account.id,
                urlString: normalized
            )
            if let index = candidate.firstIndex(where: { $0.id == recordID }) {
                // Never silently transfer a record from
                // another group (P2-15): the same account+
                // URL sighted via a second group keeps its
                // original group registration.
                guard candidate[index].groupID == groupID
                else { continue }
                var updated = candidate[index]
                updated.groupID = groupID
                updated.accountName = account.shareableName
                if !item.title.isEmpty {
                    updated.title = String(item.title.prefix(200))
                }
                updated.urlString = normalized
                if updated.invalidReason == .memberRemoved
                    || updated.invalidReason == .threadMissing {
                    updated.invalidReason = nil
                }
                // Throttled (see threadLastSeenRefreshInterval):
                // a material change refreshes it for free, a
                // pure re-sighting only once it is an hour stale.
                if updated != candidate[index]
                    || now.timeIntervalSince(candidate[index].lastSeenAt)
                        >= Self.threadLastSeenRefreshInterval {
                    updated.lastSeenAt = now
                }
                candidate[index] = updated
            } else {
                candidate.append(MergedThreadRecord(
                    id: recordID,
                    groupID: groupID,
                    accountID: account.id,
                    accountName: account.shareableName,
                    title: String(item.title.prefix(200)),
                    urlString: normalized,
                    lastSeenAt: now,
                    invalidReason: nil
                ))
            }
        }
        if pageNotFound, let currentURLString {
            let normalized = MergedThreadRecord.normalizedURLString(currentURLString)
            let recordID = MergedThreadRecord.makeID(
                accountID: account.id,
                urlString: normalized
            )
            if let index = candidate.firstIndex(where: { $0.id == recordID }),
               candidate[index].groupID == groupID {
                candidate[index].invalidReason = .threadMissing
            }
        }
        // Cap per group at the 80 most recently seen, per spec.
        let groupRecords = candidate
            .filter { $0.groupID == groupID }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
        if groupRecords.count > 80 {
            let keep = Set(groupRecords.prefix(80).map(\.id))
            candidate = candidate.filter {
                $0.groupID != groupID || keep.contains($0.id)
            }
        }
        // Global cap too: 80/group x many groups used to pass
        // 1000, get truncated on next load, and the truncated
        // candidate then overwrote the raw tail permanently.
        // Evict globally oldest first.
        if candidate.count > AccountLimits.maxMergedThreads {
            let keep = Set(
                candidate.sorted { $0.lastSeenAt > $1.lastSeenAt }
                    .prefix(AccountLimits.maxMergedThreads).map(\.id)
            )
            candidate = candidate.filter { keep.contains($0.id) }
        }
        guard candidate != mergedThreads else { return }
        // Publish now, persist batched (see
        // pendingThreadScanCommit). The flush commits whatever
        // mergedThreads holds then, so records added by later
        // members/passes -- and any intervening edit that did not
        // itself commit -- ride the same single write.
        mergedThreads = candidate
        scheduleThreadScanCommit()
    }

    private func scheduleThreadScanCommit() {
        threadScanCommitGeneration += 1
        pendingThreadScanCommit?.cancel()
        pendingThreadScanCommit = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: Self.threadScanCommitDelayNanoseconds
            )
            guard !Task.isCancelled, let self else { return }
            self.pendingThreadScanCommit = nil
            // Async flush (captures current mergedThreads);
            // scan records are rediscoverable cache data and
            // never warranted blocking the main actor.
            self.flushAutoCommit()
        }
    }

    func removeThread(id: String) {
        ensureMergedThreadsDecoded()
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            threads: mergedThreads.filter { $0.id != id }
        )
    }

    func clearThreadInvalid(id: String) {
        ensureMergedThreadsDecoded()
        let candidate = mergedThreads.map { record -> MergedThreadRecord in
            guard record.id == id else { return record }
            var updated = record
            updated.invalidReason = nil
            return updated
        }
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            threads: candidate
        )
    }

    // MARK: - Settings

    // Settings setters no-op on an unchanged value: a redundant
    // persist is a full serialize + backup rotation + fsync on
    // the main actor, felt as a tap hitch in Settings.
    func setLanguageMode(_ mode: LanguageMode) {
        guard languageMode != mode else { return }
        languageMode = mode
        scheduleSettingsPersist()
    }

    func setAutoApproveLevel(_ level: Int) {
        let clamped = min(1, max(0, level))
        guard autoApproveLevel != clamped else { return }
        autoApproveLevel = clamped
        scheduleSettingsPersist()
    }

    func setTaskBoardEnabled(_ enabled: Bool) {
        guard taskBoardEnabled != enabled else { return }
        taskBoardEnabled = enabled
        scheduleSettingsPersist()
    }

    /// Coalesced settings persistence: a settings tap used to run
    /// the full serialize + backup rotation + fsync synchronously
    /// on the main actor, felt as a hitch under the sheet/toggle
    /// animation. The value publishes immediately (UI is live);
    /// the write lands after a short quiet window, merging rapid
    /// toggles into one commit. Any other commit in the meantime
    /// serializes the current settings and cancels this (see
    /// commit). Trade-off: killing the app inside the 300ms
    /// window loses only the last settings change, never account
    /// data.
    private func scheduleSettingsPersist() {
        // Async coalesced commit: the flush itself no longer
        // blocks the main actor on serialize+rotation+fsync.
        scheduleAutoCommit(delayNanoseconds: 300_000_000)
    }

    func noteUpdateCheck(info: UpdateChecker.UpdateInfo?) {
        // In-memory timestamp always updates, so the check does
        // not re-run on every appearance this launch.
        lastUpdateCheckAt = Int64(Date().timeIntervalSince1970 * 1000)
        if updateInfo != info { updateInfo = info }
        // But an automatic timestamp persist must never write in
        // a corrupt state: behind the load-failure screen the
        // in-memory state is an empty placeholder and persisting
        // it would overwrite the damaged main file (commit()
        // refuses that outright), and while backup rotation is
        // frozen the incomplete-derived main should not be
        // churned by a background check either. The timestamp
        // simply stays unpersisted; the next launch rechecks,
        // or the user's next explicit commit carries it.
        guard loadFailure == nil, !backupRotationFrozen else { return }
        scheduleSettingsPersist()
    }

    var updateCheckDue: Bool {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return now - lastUpdateCheckAt >= 24 * 60 * 60 * 1000
    }

    // MARK: - Login state

    /// Refreshes login dots. Throttled by default: only the
    /// selected account, accounts with no known state, and
    /// accounts not probed in the last 60s are swept -- the
    /// old every-account sweep ran on each list-open and
    /// foreground, one cookie-store read per account, for
    /// dots that rarely change. `force` (credential import,
    /// where cookies just changed under known accounts)
    /// sweeps everyone.
    func refreshLoginStates(force: Bool = false) {
        guard isLoaded else { return }
        // Coalesce: a second call while a sweep is running does
        // not start a parallel sweep over the same cookie store;
        // it queues one trailing sweep so accounts added (or
        // cookies changed) after this sweep's snapshot are still
        // picked up.
        guard !loginStatesRefreshInFlight else {
            loginStatesRefreshQueued = true
            loginStatesRefreshQueuedForce =
                loginStatesRefreshQueuedForce || force
            return
        }
        let now = Date()
        let ids = accounts.map(\.id).filter { id in
            force || id == selectedAccountID
                || loginStates[id] == nil
                || now.timeIntervalSince(
                    lastLoginProbeAt[id] ?? .distantPast
                ) >= 60
        }
        guard !ids.isEmpty else { return }
        loginStatesRefreshInFlight = true
        // Batch: one publish for the whole sweep. Per-account
        // assignment fired objectWillChange (whole-tree re-render,
        // including any open sheet) once per account as each
        // cookie-store read landed.
        Task { @MainActor in
            var probed: [UUID: (token: UUID, state: LoginState)] = [:]
            for id in ids {
                let token = UUID()
                loginStateProbeTokens[id] = token
                let state = await CookieService.loginState(for: id)
                lastLoginProbeAt[id] = Date()
                probed[id] = (token, state)
            }
            // Merge onto the CURRENT states, applying only
            // results whose token is still current: a
            // single-account refresh that landed during the
            // sweep is newer than the sweep's snapshot and must
            // not be overwritten by it. Entries for accounts
            // deleted while awaiting are dropped.
            let liveIDs = Set(accounts.map(\.id))
            var next = loginStates.filter {
                liveIDs.contains($0.key)
            }
            for (id, result) in probed
            where liveIDs.contains(id)
                && loginStateProbeTokens[id] == result.token {
                next[id] = result.state
            }
            if next != loginStates { loginStates = next }
            loginStatesRefreshInFlight = false
            if loginStatesRefreshQueued {
                loginStatesRefreshQueued = false
                let queuedForce = loginStatesRefreshQueuedForce
                loginStatesRefreshQueuedForce = false
                refreshLoginStates(force: queuedForce)
            }
        }
    }

    /// Awaitable variant: callers that must act on the fresh
    /// result (login-prompt confirmation) wait for this probe
    /// instead of guessing with a fixed delay (56 audit P2-15).
    @discardableResult
    func refreshLoginStateAwait(id: UUID) async -> LoginState {
        let token = UUID()
        loginStateProbeTokens[id] = token
        let state = await CookieService.loginState(for: id)
        lastLoginProbeAt[id] = Date()
        guard loginStateProbeTokens[id] == token,
              accounts.contains(where: { $0.id == id }) else {
            return loginStates[id] ?? .unknown
        }
        if loginStates[id] != state { loginStates[id] = state }
        return state
    }

    func refreshLoginState(id: UUID) {
        let token = UUID()
        loginStateProbeTokens[id] = token
        Task { @MainActor in
            let state = await CookieService.loginState(for: id)
            lastLoginProbeAt[id] = Date()
            // Token-bound: a newer probe for this account (or
            // its deletion) supersedes this result.
            guard loginStateProbeTokens[id] == token,
                  accounts.contains(where: { $0.id == id }) else {
                return
            }
            if loginStates[id] != state { loginStates[id] = state }
        }
    }

    /// Stores a freshly detected sign-in identity (email/phone).
    /// Publishes to memory immediately and persists via the
    /// coalesced async commit (backup rotation included), only
    /// when the value actually changed, so probe results never
    /// churn the file or block the main actor on fsync. A
    /// user-chosen name is untouched; identity only drives the
    /// display of automatic accounts.
    func applyDetectedIdentity(id: UUID, identity: String) {
        let cleaned = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 128,
              let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].identity != cleaned else {
            return
        }
        accounts[index].identity = cleaned
        scheduleAutoCommit(delayNanoseconds: 800_000_000)
    }

    // MARK: - Avatar images

    /// Stores a freshly fetched automatic (Muse assistant) avatar.
    /// Re-checks the source at apply time so a custom avatar chosen
    /// while the fetch was in flight always wins; an unchanged URL
    /// hash with the image already on disk is a no-op. The file
    /// write runs detached and persistence is the coalesced
    /// async commit (this automatic path used to block the main
    /// actor on save + full commit fsync); the replaced file is
    /// deleted only after a successful write that no longer
    /// references it (drainAvatarCleanups).
    func applyAutoAvatar(
        id: UUID, imageData: Data, imageExtension: String, sourceURLHash: String
    ) {
        // Header-only validation via ImageIO: UIImage(data:)
        // fully decoded up to 5MB on the main actor just to
        // answer "is this an image".
        guard imageData.count <= 5 * 1024 * 1024,
              let imageSource = CGImageSourceCreateWithData(
                  imageData as CFData, nil
              ),
              CGImageSourceGetCount(imageSource) > 0,
              let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].avatarImageSource == .auto else {
            return
        }
        let generation = (autoAvatarGenerations[id] ?? 0) + 1
        autoAvatarGenerations[id] = generation
        if accounts[index].autoAvatarURLHash == sourceURLHash,
           let existing = accounts[index].avatarImageFileName,
           avatarImageFileExists(fileName: existing) {
            return
        }
        let directory = avatarsDirectory
        Task { @MainActor [weak self] in
            let fileName = await Task.detached(
                priority: .utility
            ) {
                Self.saveAvatarImageFile(
                    data: imageData, accountID: id,
                    extension: imageExtension, directory: directory
                )
            }.value
            guard let self, let fileName else { return }
            // Re-check after the await: account may be deleted,
            // a custom avatar may have won, a newer auto-avatar
            // fetch may have superseded this one (generation),
            // or a newer auto avatar may already carry this hash.
            guard self.autoAvatarGenerations[id] == generation,
                  let index = self.accounts.firstIndex(
                      where: { $0.id == id }
                  ),
                  self.accounts[index].avatarImageSource == .auto
            else {
                if !self.accounts.contains(where: {
                    $0.avatarImageFileName == fileName
                }) {
                    self.deleteAvatarImage(fileName: fileName)
                }
                return
            }
            if self.accounts[index].autoAvatarURLHash
                == sourceURLHash,
               self.accounts[index].avatarImageFileName == fileName {
                return
            }
            let oldFileName = self.accounts[index].avatarImageFileName
            self.missingAvatarFiles.remove(fileName)
            self.accounts[index].avatarImageFileName = fileName
            self.accounts[index].avatarImageSource = .auto
            self.accounts[index].autoAvatarURLHash = sourceURLHash
            if let oldFileName, oldFileName != fileName {
                self.pendingAvatarCleanups.append(oldFileName)
            }
            self.scheduleAutoCommit(delayNanoseconds: 800_000_000)
        }
    }

    /// Content-addressed avatar file: `<accountID>-<SHA256 hex>.<ext>`.
    private func saveAvatarImage(data: Data, accountID: UUID, extension ext: String) -> String? {
        guard let fileName = Self.saveAvatarImageFile(
            data: data, accountID: accountID, extension: ext,
            directory: avatarsDirectory
        ) else { return nil }
        missingAvatarFiles.remove(fileName)
        return fileName
    }

    private nonisolated static func saveAvatarImageFile(
        data: Data, accountID: UUID, extension ext: String,
        directory: URL
    ) -> String? {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02X", $0) }.joined()
        let safeExtension = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        let fileName = "\(accountID.uuidString)-\(hex).\(safeExtension.isEmpty ? "jpg" : safeExtension)"
        let url = directory.appendingPathComponent(fileName)
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try data.write(to: url, options: [.atomic])
            }
            return fileName
        } catch {
            return nil
        }
    }

    private func deleteAvatarImage(fileName: String) {
        avatarCache.removeValue(forKey: fileName)
        rememberMissingAvatar(fileName)
        try? fileManager.removeItem(
            at: avatarsDirectory.appendingPathComponent((fileName as NSString).lastPathComponent)
        )
    }

    /// Existence/size check without reading the file (the
    /// has-cached-image probes only need a yes/no; reading up to
    /// 5MB on the main actor per probe was wasted work).
    func avatarImageFileExists(fileName: String) -> Bool {
        let url = avatarsDirectory.appendingPathComponent(
            (fileName as NSString).lastPathComponent
        )
        guard let size = fileSize(at: url) else { return false }
        return size > 0 && size <= 5 * 1024 * 1024
    }

    /// Avatar bytes + base64 for credential export, read and
    /// encoded off the main actor: export used to read up to
    /// 5MB per account and base64-encode it synchronously on
    /// the main actor inside the export loop.
    func avatarExportPayload(
        fileName: String
    ) async -> (byteCount: Int, base64: String)? {
        let url = avatarsDirectory.appendingPathComponent(
            (fileName as NSString).lastPathComponent
        )
        return await Task.detached(priority: .userInitiated) {
            let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path)
            if let size = (attributes?[.size] as? NSNumber)?.intValue,
               size > 5 * 1024 * 1024 {
                return nil
            }
            guard let data = try? Data(contentsOf: url),
                  data.count <= 5 * 1024 * 1024 else {
                return nil
            }
            return (byteCount: data.count,
                    base64: data.base64EncodedString())
        }.value
    }

    /// Display avatar, downsampled to at most 192px (largest tile
    /// is 64pt) via ImageIO thumbnailing, which decodes at target
    /// size instead of materialising the full image -- imported
    /// avatars can be up to 5MB / thousands of pixels, and this is
    /// called from view bodies on the main actor. Cached by the
    /// content-addressed file name; misses are negative-cached so
    /// a missing file is not re-stat'ed on every render.
    ///
    /// Cache misses decode off the main thread and return nil
    /// for now (letter placeholder); the tile re-renders when
    /// the avatarRefresh signal bumps. No file IO in the body path
    /// at all: the old small-file synchronous stat+read+decode
    /// ran inside view bodies per tile, and cold-start
    /// predecode covers the launch flash for known avatars.
    func avatarImage(for account: Account) -> UIImage? {
        guard let fileName = account.avatarImageFileName else { return nil }
        return avatarImage(fileName: fileName)
    }

    func avatarImage(fileName: String) -> UIImage? {
        if let cached = avatarCache[fileName] {
            return cached
        }
        // B1: an avatar pre-decoded off-main at cold start is
        // adopted instead of decoding synchronously in body.
        if let predecoded = AvatarPredecodeCache.shared.image(
            fileName: fileName
        ) {
            cacheAvatar(predecoded, fileName: fileName)
            return predecoded
        }
        if missingAvatarFiles.contains(fileName) {
            return nil
        }
        let url = avatarsDirectory.appendingPathComponent(
            (fileName as NSString).lastPathComponent
        )
        loadAvatarAsync(fileName: fileName, url: url)
        return nil
    }

    private func cacheAvatar(_ image: UIImage, fileName: String) {
        if avatarCache.count >= 96 {
            // Evict half instead of clearing all: a full clear
            // made every visible tile re-decode on next render.
            for key in Array(avatarCache.keys.prefix(48)) {
                avatarCache.removeValue(forKey: key)
            }
        }
        avatarCache[fileName] = image
    }

    private func rememberMissingAvatar(_ fileName: String) {
        if missingAvatarFiles.count >= 256 {
            missingAvatarFiles.removeAll()
        }
        missingAvatarFiles.insert(fileName)
    }

    private func loadAvatarAsync(fileName: String, url: URL) {
        guard !avatarLoadsInFlight.contains(fileName) else { return }
        avatarLoadsInFlight.insert(fileName)
        DispatchQueue.global(qos: .utility).async {
            // 5MB cap checked here, off-main (stat included):
            // an oversized replaced file is never loaded whole.
            let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue
            let data: Data?
            if let size, size > 5 * 1024 * 1024 {
                data = nil
            } else {
                // Re-check the byte count actually read (file
                // swapped between the stat and this read).
                data = (try? Data(contentsOf: url)).flatMap {
                    $0.count <= 5 * 1024 * 1024 ? $0 : nil
                }
            }
            let image = data.flatMap { Self.downsampledAvatar($0) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.avatarLoadsInFlight.remove(fileName)
                    if let image {
                        self.cacheAvatar(image, fileName: fileName)
                        self.scheduleAvatarVersionBump()
                    } else {
                        self.rememberMissingAvatar(fileName)
                    }
                }
            }
        }
    }

    /// B1: cold-start avatar prewarm landed; re-render tiles
    /// so letter placeholders swap to the pre-decoded images.
    func noteAvatarPrewarmLanded() {
        scheduleAvatarVersionBump()
    }

    /// Coalesces a burst of async avatar loads (launch with many
    /// accounts) into one publish.
    private func scheduleAvatarVersionBump() {
        guard !avatarVersionBumpScheduled else { return }
        avatarVersionBumpScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.avatarVersionBumpScheduled = false
                self.avatarRefresh.bump()
            }
        }
    }

    nonisolated private static func downsampledAvatar(
        _ data: Data
    ) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 192
        ]
        var verifiedWithinPixelCap = false
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            // Header-only pixel-size check before any decode: a
            // small compressed file can still declare enormous
            // dimensions (decompression bomb), and thumbnailing
            // some formats decodes far more than the 192px
            // output. Over the cap the avatar falls back to the
            // letter placeholder, like an undecodable file.
            if let properties = CGImageSourceCopyPropertiesAtIndex(
                   source, 0, nil
               ) as? [String: Any],
               let width = (properties[kCGImagePropertyPixelWidth as String]
                   as? NSNumber)?.intValue,
               let height = (properties[kCGImagePropertyPixelHeight as String]
                   as? NSNumber)?.intValue {
                guard width > 0, height > 0,
                      width <= 4096, height <= 4096 else {
                    return nil
                }
                verifiedWithinPixelCap = true
            }
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                   source, 0, options as CFDictionary
               ) {
                return UIImage(cgImage: thumbnail, scale: 3, orientation: .up)
            }
        }
        // Full-size fallback only for small data whose dimensions
        // were verified above: UIImage(data:) on a multi-MB (or
        // dimension-bomb) import materialised the whole bitmap on
        // the main thread just to fill a 44pt tile. Large or
        // unverifiable data ImageIO cannot thumbnail is treated
        // as missing.
        guard verifiedWithinPixelCap, data.count <= 512 * 1024 else {
            return nil
        }
        return UIImage(data: data)
    }

    private func defaultAccountName(index: Int) -> String {
        L10n.resolvedLanguage(.system) == .zh ? "账号 \(index)" : "Account \(index)"
    }
}
