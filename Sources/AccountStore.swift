import Combine
import Darwin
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
/// main file (tmp + fsync file + rename + fsync directory, all on a
/// serial background queue; the main actor only publishes the
/// candidate and later the durable/rolled-back result). Backup
/// generations are independent copies, never hard links sharing
/// the main file's inode. Rotation and `list_prev` updates only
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
@MainActor
final class AccountStore: ObservableObject {
    @Published private(set) var accounts: [Account] = []
    @Published private(set) var selectedAccountID: UUID?
    @Published private(set) var themeMode: ThemeMode = .system
    @Published private(set) var languageMode: LanguageMode = .system
    /// 0 = off, 1 = current account only. Higher levels need background
    /// keep-alive, which iOS does not allow for web views.
    @Published private(set) var autoApproveLevel: Int = 0
    @Published private(set) var loginStates: [UUID: LoginState] = [:]
    @Published private(set) var workGroups: [WorkGroup] = []
    @Published private(set) var mergedThreads: [MergedThreadRecord] = []
    @Published private(set) var taskBoardEnabled: Bool = false
    /// Liquid Glass styling (iOS 26+). Default on; turning it off
    /// falls back to material surfaces everywhere.
    @Published private(set) var liquidGlassEnabled: Bool = true
    /// Bumped whenever a proxy endpoint, password or forceProxy flag
    /// changes so the UI can rebuild affected web views (password
    /// changes are not visible in the account record itself, and a
    /// forceProxy-only toggle must still tear down a live direct
    /// page instead of leaving it loading fail-open).
    @Published private(set) var proxyRevision: Int = 0

    /// Cancels native requests (update check, proxy test)
    /// still running under an account's previous proxy
    /// pairing. Every proxyRevision bump in this store is a
    /// proxy/credential/forceProxy change (edit, import,
    /// delete, rollback), so each bump site cancels for the
    /// affected account(s) first: a fetch/test that
    /// snapshotted the old endpoint must not finish through
    /// it -- or direct -- after the account moved. Password
    /// writes already cancel inside ProxyCredentialStore and
    /// the edit form cancels on save; this covers the paths
    /// that change the pairing without either.
    private func cancelProxyBoundWork(for accountID: UUID) {
        UpdateChecker.cancelInFlight(for: accountID)
        ProxyTester.cancelInFlight(for: accountID)
    }

    private func cancelProxyBoundWork(
        for accountIDs: some Collection<UUID>
    ) {
        for accountID in accountIDs {
            cancelProxyBoundWork(for: accountID)
        }
    }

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
    /// Bumped (debounced) when an async avatar load lands, so
    /// tiles showing the letter placeholder re-render with the
    /// image. Observers already watch this store; the bump is
    /// the only publish an async load causes.
    @Published private(set) var avatarCacheVersion = 0
    private var avatarVersionBumpScheduled = false

    private let fileManager = FileManager.default
    /// Resolved once: this was a computed property, so every
    /// mainFileURL/avatar lookup paid a search-path query plus a
    /// createDirectory syscall -- including from view bodies.
    private static var cachedSupportDirectory: URL?
    private var supportDirectory: URL {
        if let cached = Self.cachedSupportDirectory { return cached }
        // Never subscript the search-path array: fall back to the
        // temporary directory so a missing Application Support path
        // degrades to a usable (if ephemeral) store instead of trapping.
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        // No createDirectory in this getter: it runs on the main
        // actor at launch. Writers create their parent directory
        // on their background queue; reads simply miss until then.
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

    /// Hard cap on stored accounts. Loading truncates beyond this and
    /// flags the load as incomplete; committing beyond it is refused
    /// outright so the app never writes a file it would truncate on
    /// the next launch.
    nonisolated private static let maxStoredAccounts = 500

    /// Seq values are ordering/default-name counters only; a
    /// hostile or damaged file carrying Int64.max must not trap
    /// the next `seq + 1`. Loaded/persisted values clamp here.
    nonisolated static let maxSeq: Int64 = 1_000_000_000

    /// Hard cap on accounts.json itself, enforced on both sides:
    /// loading refuses anything larger, and commit() refuses to
    /// write anything larger (dropping list_corrupt, then
    /// list_prev, first). Without the write side the file could
    /// grow past the load cap -- list + list_prev + list_corrupt
    /// triple the account data -- and lock the app out of its own
    /// data on the next launch.
    nonisolated private static let maxAccountsFileSize = 16 * 1024 * 1024

    /// File size without loading the file; nil when unknown.
    private func fileSize(at url: URL) -> Int? {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.intValue
    }

    /// Lightweight mirror of the selected account ID. Switching
    /// accounts only updates this (plus memory) instead of rewriting
    /// all of accounts.json; at startup it wins over the file's
    /// `currentId`, which may lag behind the last switch. Every full
    /// commit re-syncs it, so the two can never disagree about a
    /// committed state (e.g. after deleting the selected account).
    private static let currentIDDefaultsKey = "currentAccountID.v2"
    private static var cachedAvatarsDirectory: URL?
    private var avatarsDirectory: URL {
        if let cached = Self.cachedAvatarsDirectory { return cached }
        let dir = supportDirectory.appendingPathComponent("Avatars", isDirectory: true)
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

    // MARK: - Async persistence pipeline
    //
    // commit() validates and publishes the candidate on the main
    // actor, then hands a full-state snapshot to a serial
    // background queue that serializes, rotates backups and
    // writes durably (tmp + fsync + rename + fsync dir). A
    // queued-but-not-started job is coalesced into the next one
    // (full state, last wins). On success the snapshot becomes
    // the durable state; on failure of the latest job the
    // published state rolls back to the last durable snapshot
    // and saveError is shown, so the UI never keeps showing
    // state that is not on disk. Completions resolve true when
    // their generation (or a newer full-state job superseding
    // it) is durable, false only when the latest job failed
    // and the state was rolled back. Side effects that must
    // only happen for durable state (credential cleanup after
    // delete, avatar file deletion, marker clearing) hang off
    // these completions, never off the optimistic publish.

    private struct StateSnapshot {
        var accounts: [Account]
        var selectedID: UUID?
        var nextSeq: Int64
        var groups: [WorkGroup]
        var threads: [MergedThreadRecord]
        var taskBoard: Bool
        var themeMode: ThemeMode
        var languageMode: LanguageMode
        var autoApproveLevel: Int
        var liquidGlassEnabled: Bool
        var lastUpdateCheckAt: Int64
        var frozen: Bool
    }

    private struct PersistJob {
        var generation: Int
        var snapshot: StateSnapshot
        var dropListPrevCorrupt: Bool
        /// Explicit fresh start only: the three backup
        /// generations hold the abandoned accounts and must
        /// not survive to resurrect them if the fresh main is
        /// later damaged/missing.
        var dropBackupGenerations: Bool
        var suppressSaveError: Bool
    }

    private let persistence = PersistenceEngine()
    private var latestGeneration = 0
    private var durableGeneration = 0
    private var durableSnapshot: StateSnapshot?
    private var inFlightJobs: [Int: PersistJob] = [:]
    private var commitCompletions: [(generation: Int, handler: (Bool) -> Void)] = []
    /// Supersedes earlier orphan-credential sweeps: only the
    /// newest sweep may delete, so a slow enumeration cannot act
    /// on a protected set captured before a delete/rollback.
    private var orphanSweepGeneration = 0
    /// Account IDs whose Keychain credentials are being written
    /// by detached import preparation before the account is
    /// published. Registered on the main actor before any
    /// credential write, so the orphan sweep can never mistake
    /// an in-preparation account for an orphan.
    private var preparingCredentialAccountIDs: Set<UUID> = []

    /// Legacy embedded proxy passwords awaiting Keychain
    /// migration, keyed by account. commit() refuses to write
    /// (the sanitized file would drop the only copy) until
    /// every entry for a surviving account has landed.
    private var pendingLegacyProxyPasswords: [UUID: String] = [:]
    /// Accounts whose proxy password was cleared by transaction
    /// reconciliation at load (ambiguous crash state); surfaced
    /// in the recovery notice, never silent.
    private var proxyTransactionWarnings: [String] = []
    /// Accounts whose transaction reconciliation failed at
    /// load (marker/password unreadable or restore failed):
    /// password kept but blocked, marker kept for retry.
    private var proxyTransactionFailureWarnings: [String] = []
    /// Accounts whose proxy password was sealed at load
    /// because their endpoint was restored from a backup /
    /// list_prev and the stored password may belong to a
    /// newer endpoint. Named in the recovery notice.
    private var backupSealedProxyNames: [String] = []
    /// Accounts whose proxy reconciliation was deferred
    /// because an unrelated commit was in flight when the
    /// edit form asked; re-run when the pipeline settles so
    /// the password does not stay blocked forever.
    private var deferredProxyReconcileIDs: Set<UUID> = []
    /// Set when a commit carries explicit groups/threads, so
    /// a deferred background decode landing afterwards does
    /// not overwrite the user's newer edit.
    private var groupsThreadsTouched = false

    /// Legacy UserDefaults keys may only be removed after the
    /// migrated state has actually landed in accounts.json; until
    /// then they are the only copy. commit() clears them on its
    /// first success while this is set.
    private var pendingLegacyCleanup = false

    init() {
        // Deliberately synchronous (evaluated, not an oversight):
        // the file is size-capped (16 MB, typically far smaller)
        // and only the main file is parsed on the happy path --
        // backup generations and list_prev are read lazily, only
        // when the main list is incomplete or damaged (see load).
        // Moving this off the main actor would need a placeholder
        // state that every commit path (loadFailure refusal,
        // backup-freeze marker, lightweight selection, first
        // persist) must refuse to touch until the real state
        // lands; a single missed gate could overwrite good data
        // with the empty placeholder. That data-safety risk
        // outweighs shaving a bounded one-off parse at launch.
        // Everything not needed to decide the adopted state is
        // kept off this path: corrupt-archive copies run on
        // the persistence queue, login-state reads are bounded-
        // concurrency async, avatars decode async, and proxy-
        // marker reconciliation (which must finish before any
        // page can load under a possibly mispaired password)
        // enumerates the marker service once instead of reading
        // the Keychain per account. The remaining launch chores
        // (pruning, orphan sweep, website-data deletion queue,
        // Keychain sentinel, avatar pruning, first persist) are
        // deferred past the first frame below: none of them may
        // delay or destabilise first paint, and none is needed
        // to decide the adopted state.
        persistence.onResult = { [weak self] generation, success in
            // Engine always calls back on the main queue.
            MainActor.assumeIsolated {
                self?.handlePersistResult(
                    generation: generation, success: success
                )
            }
        }
        persistence.supportDirectory = supportDirectory
        load()
        // Rollback target for the first failed commit: whatever
        // load() adopted (including the first-run default and
        // the load-failure placeholder) is the state the user
        // sees, so a failed first write must not blank it.
        durableSnapshot = currentSnapshot(
            accounts: accounts, selectedID: selectedAccountID,
            nextSeq: nextSeq, groups: workGroups,
            threads: mergedThreads, taskBoard: taskBoardEnabled,
            frozen: backupRotationFrozen
        )
        // Persistent website-data deletion queue: retry
        // removals a previous launch could not finish (kill
        // mid-delete, WebKit still holding the store). The
        // live check keeps a restored account's data intact.
        // Only the (cheap) live-check closure is installed
        // synchronously; processing the queue touches WebKit
        // and is deferred with the other launch chores below.
        CookieService.websiteDataLiveCheck = { [weak self] id in
            // Store gone (termination): queued IDs were
            // already proven deleted; let removal proceed
            // rather than dropping the queue entry.
            guard let self else { return false }
            return self.accounts.contains { $0.id == id }
                || (self.durableSnapshot?.accounts.contains {
                    $0.id == id
                } ?? false)
                || self.inFlightJobs.values.contains {
                    $0.snapshot.accounts.contains { $0.id == id }
                }
        }
        // Deferred launch chores, past the first frame: the
        // yield + short sleep lets SwiftUI paint the account
        // list (and create the first web view through its own
        // gated path) before any of this competes for the main
        // actor, the Keychain, or WebKit. Order matters only
        // for the first persist: it stays last so a slow
        // sentinel/sweep scheduling step cannot delay it
        // further, and if it fails (or the app is killed
        // first) legacy migration keys stay in place for the
        // next launch; commit() removes them only after the
        // new file has landed. Each chore re-checks its own
        // guards (loadFailure / backup freeze / protected IDs)
        // at run time, so state changed in the window is
        // honoured instead of the init-time snapshot.
        let shouldPersistInitially = needsInitialPersist
        needsInitialPersist = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pruneStaleArtifacts()
                self.scheduleOrphanCredentialSweep()
                CookieService.processPendingWebsiteDataDeletions()
                self.checkKeychainSentinel()
                self.pruneOrphanAvatarFiles()
                if shouldPersistInitially {
                    self.persist()
                }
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
                ? "账号数量已达上限：现有 \(accounts.count) 个，本次导入 \(importing) 个，超过最多 \(Self.maxStoredAccounts) 个的限制，未导入任何账号。请先删除一些账号再重试。"
                : "Account limit reached: you have \(accounts.count) accounts and this import adds \(importing), over the maximum of \(Self.maxStoredAccounts). Nothing was imported; delete some accounts and retry."
        }
        return isChinese
            ? "账号数量已达上限（最多 \(Self.maxStoredAccounts) 个），修改未生效。请先删除一些账号再重试。"
            : "Account limit reached (maximum \(Self.maxStoredAccounts)); changes were not applied. Delete some accounts and retry."
    }

    // MARK: - Loading

    private struct LoadedState {
        var accounts: [Account]
        var selectedAccountID: UUID?
        var nextSeq: Int64
        var themeMode: ThemeMode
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
        var taskBoardEnabled: Bool
        var liquidGlassEnabled: Bool
        /// Raw groups/threads strings that failed to decode (or
        /// overflowed their caps). Preserved verbatim in the
        /// next main file under *_corrupt keys instead of being
        /// silently zeroed by the first commit.
        var workGroupsCorrupt: String?
        var mergedThreadsCorrupt: String?
        var groupsThreadsCorrupt: Bool
        /// Legacy embedded proxy passwords for adopted accounts,
        /// awaiting Keychain migration (never written back).
        var legacyProxyPasswords: [UUID: String]
        /// Accounts whose endpoint came from a backup/list_prev
        /// rollback rather than the adopted main list. The
        /// Keychain password may belong to a newer endpoint, so
        /// apply() seals it instead of sending it to the
        /// restored endpoint (see sealRestoredProxyPasswords).
        var restoredProxyAccountIDs: Set<UUID> = []
        /// Oversized groups/threads raw deferred to a
        /// background decode so launch does not synchronously
        /// parse multi-MB optional blobs (see apply()).
        var deferredGroupsRaw: String?
        var deferredThreadsRaw: String?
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
                recoveryNotice = composedRecoveryNotice(
                    base: (state.skippedEntries || state.incompleteData)
                        ? (backupRotationFrozen
                            ? t("backup_frozen_notice")
                            : t("recovered_notice"))
                        : nil,
                    state: state
                )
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
                // Whole-table rollback: every endpoint is a
                // restored one, so every stored password is a
                // seal candidate in apply().
                state.restoredProxyAccountIDs.formUnion(
                    state.accounts.map(\.id)
                )
                // Same safe merge as the main path: an incomplete
                // backup generation may recover its provably
                // missing IDs from older generations, nothing more.
                if !state.missingAccountIDs.isEmpty {
                    mergeMissingAccountsFromBackups(into: &state)
                }
                apply(state)
                applyLightweightCurrentID()
                removeLegacyMigrationKeys()
                recoveryNotice = composedRecoveryNotice(
                    base: backupRotationFrozen
                        ? t("backup_frozen_notice")
                        : t("recovered_notice"),
                    state: state
                )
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
            && state.accounts.count < Self.maxStoredAccounts {
            guard let candidate = try? readState(from: url) else {
                continue
            }
            for account in candidate.accounts
            where state.missingAccountIDs.contains(account.id)
                && !state.accounts.contains(where: { $0.id == account.id }) {
                guard state.accounts.count < Self.maxStoredAccounts else {
                    break
                }
                state.accounts.append(account)
                state.missingAccountIDs.remove(account.id)
                if let legacy = candidate.legacyProxyPasswords[account.id] {
                    state.legacyProxyPasswords[account.id] = legacy
                }
                state.restoredProxyAccountIDs.insert(account.id)
                merged += 1
            }
        }
        if merged > 0 {
            state.recoveredMissingAccounts = true
            let maxSeq = state.accounts.map(\.seq).max() ?? 0
            state.nextSeq = max(state.nextSeq, min(maxSeq, Self.maxSeq) + 1)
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
        let abandonedIDs = accounts.map(\.id)
        // Explicit user handling of a corrupt/incomplete state:
        // clears the backup freeze and drops list_prev/
        // list_corrupt (and groups/threads corrupt raw) AND
        // the three .bak generations, so the discarded
        // accounts cannot be resurrected by a later fallback
        // if the fresh main is damaged/missing. The drop
        // happens inside the persistence
        // job; only a durable write clears the failure screen,
        // on failure the rollback restores the placeholder and
        // the screen (and engine state) stay as they were.
        commit(
            accounts: [],
            selectedID: nil,
            nextSeq: 1,
            groups: [],
            threads: [],
            clearBackupFreeze: true,
            allowLoadFailureOverwrite: true,
            dropListPrevCorrupt: true,
            dropBackupGenerations: true
        ) { [weak self] success in
            guard success, let self else { return }
            self.loadFailure = nil
            self.removeLegacyMigrationKeys()
            // Abandoned accounts' web data must not outlive
            // the fresh start (durable queue, retried at
            // launch); credentials go through the sweep.
            for id in abandonedIDs {
                CookieService.enqueueWebsiteDataDeletion(id)
            }
            self.scheduleOrphanCredentialSweep()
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
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            clearBackupFreeze: true
        ) { [weak self] success in
            if success {
                self?.recoveryNotice = nil
                self?.scheduleOrphanCredentialSweep()
            }
        }
    }

    private func apply(_ state: LoadedState) {
        accounts = state.accounts
        selectedAccountID = state.selectedAccountID
        nextSeq = state.nextSeq
        themeMode = state.themeMode
        languageMode = state.languageMode
        autoApproveLevel = state.autoApproveLevel
        lastUpdateCheckAt = state.lastUpdateCheckAt
        // Seed the persistence engine (no job can be running
        // during load, so direct assignment is race-free).
        persistence.pendingListPrev = state.listPrev
        persistence.pendingListCorrupt = state.listCorrupt
        persistence.pendingGroupsCorrupt = state.workGroupsCorrupt
        persistence.pendingThreadsCorrupt = state.mergedThreadsCorrupt
        backupRotationFrozen = state.incompleteData
        workGroups = state.workGroups
        mergedThreads = state.mergedThreads
        taskBoardEnabled = state.taskBoardEnabled
        liquidGlassEnabled = state.liquidGlassEnabled
        pendingLegacyProxyPasswords = state.legacyProxyPasswords
        // Capture pre-migration password presence for
        // backup-restored endpoints: a password already in
        // the Keychain may belong to a newer endpoint than
        // the restored one and must be sealed; a legacy
        // embedded password migrated into an empty slot
        // belongs to the restored endpoint by construction.
        var restoredWithStoredPassword: Set<UUID> = []
        var restoredWithMarker: Set<UUID> = []
        for account in accounts
        where state.restoredProxyAccountIDs.contains(account.id)
            && account.proxySettings != nil {
            if case .marker = Self.loadProxyTransaction(
                for: account.id
            ) {
                restoredWithMarker.insert(account.id)
            }
            switch ProxyCredentialStore.passwordState(
                for: account.id, useCache: false, ignoreBlock: true
            ) {
            case .password, .unavailable, .corrupt:
                restoredWithStoredPassword.insert(account.id)
            case .noPassword:
                break
            }
        }
        migrateLegacyProxyPasswords()
        reconcileProxyTransactions()
        sealRestoredProxyPasswords(
            candidates: restoredWithStoredPassword
                .subtracting(restoredWithMarker)
        )
        scheduleDeferredGroupsThreadsDecode(state)
    }

    /// Seals the stored password of backup-restored accounts
    /// behind an unknown-password transaction marker: every
    /// later reconciliation keeps it blocked (never sent to
    /// the restored endpoint, never silently direct) until
    /// the user explicitly re-enters/confirms the password
    /// in the edit form, which replaces the marker knowingly.
    /// If the marker cannot be written, the password is
    /// cleared instead; if that fails too it stays blocked
    /// in memory and named in the notice.
    private func sealRestoredProxyPasswords(candidates: Set<UUID>) {
        for account in accounts where candidates.contains(account.id) {
            // Reconciliation may already have cleared an
            // ambiguous password; an empty slot needs no seal
            // and must not block an unauthenticated proxy.
            switch ProxyCredentialStore.passwordState(
                for: account.id, useCache: false, ignoreBlock: true
            ) {
            case .noPassword:
                continue
            case .password, .unavailable, .corrupt:
                break
            }
            if case .marker = Self.loadProxyTransaction(
                for: account.id
            ) {
                continue
            }
            let seal = ProxyTransaction(
                id: UUID(),
                oldEndpointHash: Self.endpointHash(
                    account.proxySettings
                ),
                targetEndpointHash: Self.endpointHash(
                    account.proxySettings
                ),
                oldPassword: "",
                newPassword: "",
                oldPasswordKnown: false,
                checkpoints: [ProxyTransaction.Checkpoint(
                    endpointHash: Self.endpointHash(
                        account.proxySettings
                    ),
                    password: "",
                    passwordKnown: false
                )]
            )
            let written = (try? JSONEncoder().encode(seal)).map {
                KeychainHelper.save(
                    $0, account: account.id.uuidString,
                    service: Self.proxyTransactionService
                )
            } ?? false
            if !written,
               !ProxyCredentialStore.setPassword("", for: account.id) {
                NSLog("MuseLauncher: backup proxy seal failed")
            }
            ProxyCredentialStore.markPasswordUnusable(for: account.id)
            backupSealedProxyNames.append(account.shareableName)
        }
    }

    /// Background decode for oversized groups/threads raw
    /// deferred by readState. The raw stays preserved under
    /// *_corrupt in the persistence engine until the decoded
    /// values land, so a commit in between cannot destroy
    /// it; a user groups/threads edit in between wins and
    /// the raw remains preserved with a notice.
    private func scheduleDeferredGroupsThreadsDecode(
        _ state: LoadedState
    ) {
        guard state.deferredGroupsRaw != nil
            || state.deferredThreadsRaw != nil else { return }
        let groupsRaw = state.deferredGroupsRaw
        let threadsRaw = state.deferredThreadsRaw
        Task.detached(priority: .utility) { [weak self] in
            let groups = groupsRaw.map {
                AccountStore.decodeWorkGroups($0)
            }
            let threads = threadsRaw.map {
                AccountStore.decodeMergedThreads($0)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard !self.groupsThreadsTouched else {
                    if self.recoveryNotice == nil {
                        self.recoveryNotice = self.t(
                            "groups_threads_corrupt_notice"
                        )
                    }
                    return
                }
                var changed = false
                if let groups {
                    if self.workGroups != groups.values {
                        self.workGroups = groups.values
                        changed = true
                    }
                    if !groups.isCorrupt {
                        self.persistence.enqueueClearCorrupt(
                            groups: true, threads: false
                        )
                    }
                }
                if let threads {
                    if self.mergedThreads != threads.values {
                        self.mergedThreads = threads.values
                        changed = true
                    }
                    if !threads.isCorrupt {
                        self.persistence.enqueueClearCorrupt(
                            groups: false, threads: true
                        )
                    }
                }
                if changed {
                    self.persist()
                }
            }
        }
    }

    /// Recovery notice plus the warnings that must never be
    /// silent: invalid/forced-but-missing proxies (retained
    /// and fail-closed, named here) and damaged groups/threads
    /// data (preserved raw, not zeroed). Returns nil when
    /// there is nothing to say.
    private func composedRecoveryNotice(
        base: String?, state: LoadedState
    ) -> String? {
        var parts: [String] = []
        if let base { parts.append(base) }
        if state.groupsThreadsCorrupt {
            parts.append(t("groups_threads_corrupt_notice"))
        }
        let invalidNames = accounts
            .filter(\.hasInvalidProxy)
            .map(\.shareableName)
        if !invalidNames.isEmpty {
            parts.append(
                t("proxy_invalid_blocked_names")
                    + Self.nameList(invalidNames)
            )
        }
        if !proxyTransactionWarnings.isEmpty {
            parts.append(
                t("proxy_password_cleared_names")
                    + Self.nameList(proxyTransactionWarnings)
            )
            proxyTransactionWarnings = []
        }
        if !proxyTransactionFailureWarnings.isEmpty {
            let isChinese = (languageMode == .system
                ? Self.systemLanguage : languageMode) == .zh
            parts.append(
                (isChinese
                    ? "以下账号的代理密码保存中断且暂时无法核对，已保留密码但阻止其加载（不会错配到其他代理，也不会改走直连），请编辑该账号重试读取或重新填写密码："
                    : "These accounts had an interrupted proxy password save that could not be verified yet; the password was kept but loading is blocked (it will not be paired with another proxy or fall back to direct). Edit the account to retry reading or re-enter the password: ")
                    + Self.nameList(proxyTransactionFailureWarnings)
            )
            proxyTransactionFailureWarnings = []
        }
        if !backupSealedProxyNames.isEmpty {
            let isChinese = (languageMode == .system
                ? Self.systemLanguage : languageMode) == .zh
            parts.append(
                (isChinese
                    ? "以下账号的代理端点是从备份恢复的，为避免把当前保存的密码发送到旧端点，密码已被封存、代理加载被阻止；请编辑该账号确认端点并重新填写密码："
                    : "These accounts had their proxy endpoint restored from a backup; to avoid sending the currently stored password to the old endpoint it has been sealed and proxy loading is blocked. Edit the account to confirm the endpoint and re-enter the password: ")
                    + Self.nameList(backupSealedProxyNames)
            )
            backupSealedProxyNames = []
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Keychain access-group sentinel. Re-signing with a
    /// different team (or restoring onto a new device, where
    /// ThisDeviceOnly items do not travel) makes every stored
    /// proxy password / pending cookie silently inaccessible:
    /// reads come back notFound/failed and look exactly like
    /// "no password stored". A sentinel item plus a
    /// UserDefaults flag distinguish that from a genuine
    /// first run: flag set but sentinel gone/unreadable means
    /// the old Keychain contents are unreachable and the user
    /// must re-enter proxy passwords / sign in again. The
    /// sentinel is (re)created under the current access
    /// group either way so the next loss is detectable too.
    private func checkKeychainSentinel() {
        let flagKey = "keychainSentinelEstablished.v1"
        let service = "com.misskey24.muselauncher.sentinel"
        let established = UserDefaults.standard.bool(forKey: flagKey)
        let readable: Bool
        switch KeychainHelper.loadResult(
            account: "sentinel", service: service
        ) {
        case .found(let data):
            readable = data == Data("muselauncher".utf8)
        case .notFound, .failed:
            readable = false
        }
        if established, !readable, !accounts.isEmpty {
            let isChinese = (languageMode == .system
                ? Self.systemLanguage : languageMode) == .zh
            let notice = isChinese
                ? "检测到钥匙串凭据不可用（通常是换签名团队覆盖安装或换机恢复导致）：之前保存的代理密码和待恢复登录状态可能已无法读取，代理会因此被阻止或需要重新填写密码，账号也可能需要重新登录。这不是账号数据丢失，账号列表本身完好。"
                : "Stored Keychain credentials are unavailable (usually caused by re-signing with a different team or restoring onto a new device): previously saved proxy passwords and pending sign-ins may be unreadable, so proxies may be blocked until you re-enter their passwords and accounts may need to sign in again. Your account list itself is intact."
            recoveryNotice = [recoveryNotice, notice]
                .compactMap { $0 }.joined(separator: "\n\n")
        }
        if !readable,
           KeychainHelper.save(
               Data("muselauncher".utf8),
               account: "sentinel", service: service
           ) {
            UserDefaults.standard.set(true, forKey: flagKey)
        }
    }

    /// Bounded name list for notices: first 10, then a count.
    nonisolated static func nameList(_ names: [String]) -> String {
        let shown = names.prefix(10).joined(separator: ", ")
        return names.count > 10
            ? shown + " (+" + String(names.count - 10) + ")"
            : shown
    }

    /// Bounded file read: stat-then-read is a TOCTOU hole (a
    /// file growing between the size check and Data(contentsOf:)
    /// was loaded unbounded). Reads at most limit+1 bytes so
    /// an oversized file is proven oversized without loading it.
    nonisolated static func boundedRead(
        _ url: URL, limit: Int
    ) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1),
              data.count <= limit else {
            return nil
        }
        return data
    }

    private func readState(from url: URL) throws -> LoadedState {
        guard let data = Self.boundedRead(
                  url, limit: Self.maxAccountsFileSize
              ),
              // Duplicate JSON keys: JSONSerialization keeps
              // the last value, so a crafted file could carry
              // two "list" values and different readers would
              // adopt different account tables.
              CredentialArchive.hasNoDuplicateKeys(data),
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
        var legacyProxyPasswords: [UUID: String] = [:]
        var restoredProxyAccountIDs: Set<UUID> = []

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
                    guard parsed.accounts.count < Self.maxStoredAccounts else {
                        break
                    }
                    parsed.accounts.append(account)
                    parsed.missingAccountIDs.remove(account.id)
                    if let legacy = prevParsed.legacyProxyPasswords[account.id] {
                        parsed.legacyProxyPasswords[account.id] = legacy
                    }
                    restoredProxyAccountIDs.insert(account.id)
                    recoveredMissingAccounts = true
                }
            }
            loadedAccounts = parsed.accounts
            legacyProxyPasswords = parsed.legacyProxyPasswords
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
            restoredProxyAccountIDs = Set(recovered.accounts.map(\.id))
            legacyProxyPasswords = recovered.legacyProxyPasswords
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

        let persistedNext = min(
            max((root["nextId"] as? NSNumber)?.int64Value ?? 1, 1),
            Self.maxSeq
        )
        let maxSeq = loadedAccounts.map(\.seq).max() ?? 0
        let nextSeq = max(min(maxSeq, Self.maxSeq) + 1, persistedNext)

        var selected: UUID?
        if let current = root["currentId"] as? String,
           let uuid = UUID(uuidString: current),
           loadedAccounts.contains(where: { $0.id == uuid }) {
            selected = uuid
        } else {
            selected = loadedAccounts.first?.id
        }

        // Present-but-wrong-typed root fields are damage, not
        // defaults: flag them (recovery notice + list_corrupt
        // preservation) instead of silently resetting settings.
        for key in ["themeMode", "language", "currentId",
                    "list_prev", "list_corrupt", "workGroups",
                    "mergedThreads", "workGroups_corrupt",
                    "mergedThreads_corrupt"]
        where root[key] != nil && !(root[key] is String) {
            skipped = true
        }
        for key in ["nextId", "autoApproveLevel", "lastUpdateCheckAt"]
        where root[key] != nil && !(root[key] is NSNumber) {
            skipped = true
        }
        for key in ["backupFreeze", "taskBoardEnabled",
                    "liquidGlassEnabled"] {
            guard let raw = root[key] else { continue }
            let isBool = (raw as? NSNumber).map {
                CFGetTypeID($0 as CFTypeRef) == CFBooleanGetTypeID()
            } ?? false
            if !isBool { skipped = true }
        }
        if skipped {
            listCorrupt = listString
        }
        // Oversized optional blobs decode in the background
        // after launch instead of blocking it; the raw is
        // preserved as *_corrupt until the decode lands.
        let groupsRaw = root["workGroups"] as? String
        let threadsRaw = root["mergedThreads"] as? String
        let deferGroups = (groupsRaw?.count ?? 0) > 512 * 1024
        let deferThreads = (threadsRaw?.count ?? 0) > 512 * 1024
        let groupsDecoded = deferGroups
            ? (values: [WorkGroup](), corruptRaw: groupsRaw,
               isCorrupt: false)
            : Self.decodeWorkGroups(groupsRaw)
        let threadsDecoded = deferThreads
            ? (values: [MergedThreadRecord](),
               corruptRaw: threadsRaw, isCorrupt: false)
            : Self.decodeMergedThreads(threadsRaw)
        return LoadedState(
            accounts: loadedAccounts,
            selectedAccountID: selected,
            nextSeq: nextSeq,
            themeMode: ThemeMode(rawValue: root["themeMode"] as? String ?? "") ?? .system,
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
            workGroups: groupsDecoded.values,
            mergedThreads: threadsDecoded.values,
            taskBoardEnabled: root["taskBoardEnabled"] as? Bool ?? false,
            liquidGlassEnabled: root["liquidGlassEnabled"] as? Bool ?? true,
            workGroupsCorrupt: groupsDecoded.corruptRaw
                ?? (root["workGroups_corrupt"] as? String),
            mergedThreadsCorrupt: threadsDecoded.corruptRaw
                ?? (root["mergedThreads_corrupt"] as? String),
            groupsThreadsCorrupt: groupsDecoded.isCorrupt
                || threadsDecoded.isCorrupt,
            legacyProxyPasswords: legacyProxyPasswords,
            restoredProxyAccountIDs: restoredProxyAccountIDs,
            deferredGroupsRaw: deferGroups ? groupsRaw : nil,
            deferredThreadsRaw: deferThreads ? threadsRaw : nil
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
        /// Legacy embedded passwords of adopted accounts only.
        var legacyProxyPasswords: [UUID: String] = [:]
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
        // The cap applies to adopted accounts, never to raw
        // indices: invalid/duplicate entries early in the list
        // must not push valid accounts past an index cutoff
        // into "missing" (which froze backup rotation for a
        // list that actually fits). Entries that cannot be
        // adopted because the cap is genuinely full are still
        // accounted for by ID below, so they can be merged
        // back if room frees up; a raw count over the cap made
        // only of exact duplicates/invalid entries is not by
        // itself an incomplete load.
        // Bound launch work: a hostile/corrupt list can hold
        // hundreds of thousands of tiny entries inside the
        // 16MB cap. Past this many raw entries the remainder
        // is unrecoverable missing data (freeze + notice),
        // not an unbounded main-thread loop.
        if rawArray.count > 5_000 {
            parsed.skippedEntries = true
            parsed.hasUnrecoverableMissing = true
        }
        for entry in rawArray.prefix(5_000) {
            let object = entry as? [String: Any]
            let entryID = (object?["id"] as? String)
                .flatMap(UUID.init(uuidString:))
            if parsed.accounts.count < Self.maxStoredAccounts,
               let object,
               let id = entryID,
               adoptedRawByID[id] == nil,
               let name = object["name"] as? String,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                adoptedRawByID[id] = object
                let proxy = Self.proxySettings(from: object)
                if let legacyPassword = proxy.legacyPassword,
                   !legacyPassword.isEmpty {
                    parsed.legacyProxyPasswords[id] = legacyPassword
                }
                // Field-level damage (wrong type or over the
                // clip caps below) must not be silently
                // dropped/truncated: flag the load so the
                // recovery notice shows and list_corrupt
                // preserves the original record.
                func damagedString(
                    _ key: String, maxCount: Int
                ) -> Bool {
                    guard let raw = object[key] else { return false }
                    guard let value = raw as? String else {
                        return true
                    }
                    return value.count > maxCount
                }
                if name.count > 64
                    || damagedString("identity", maxCount: 128)
                    || damagedString("avatar", maxCount: 8)
                    || damagedString("avatarImage", maxCount: 255)
                    || damagedString(
                        "avatarImageSource", maxCount: 32
                    )
                    || damagedString(
                        "autoAvatarURLHash", maxCount: 128
                    )
                    || damagedString("colorHex", maxCount: 16)
                    || (object["seq"] != nil
                        && !(object["seq"] is NSNumber))
                    || (object["nameCustom"] != nil
                        && !((object["nameCustom"] as? NSNumber)
                            .map {
                                CFGetTypeID($0 as CFTypeRef)
                                    == CFBooleanGetTypeID()
                            } ?? false))
                    || (object["tags"] != nil
                        && !((object["tags"] as? [String]).map {
                            $0.count <= 20
                                && $0.allSatisfy { $0.count <= 32 }
                        } ?? false)) {
                    parsed.skippedEntries = true
                }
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
                    // File name only, same rule as Account's
                    // decoder: a stored path must not be
                    // silently re-pointed at a same-named file
                    // in Avatars via lastPathComponent.
                    avatarImageFileName: (object["avatarImage"] as? String)
                        .flatMap { value in
                            guard !value.isEmpty, value.count <= 255,
                                  !value.contains("/"),
                                  !value.contains("\\"),
                                  value != ".", value != "..",
                                  !value.unicodeScalars.contains(
                                      where: {
                                          CharacterSet
                                              .controlCharacters
                                              .contains($0)
                                      }
                                  ) else { return nil }
                            return value
                        },
                    // Absent on older records: Account init infers
                    // custom when an image exists, auto when it does not.
                    avatarImageSource: (object["avatarImageSource"] as? String)
                        .flatMap(AvatarImageSource.init(rawValue:)),
                    autoAvatarURLHash: (object["autoAvatarURLHash"] as? String)
                        .flatMap { $0.isEmpty ? nil : String($0.prefix(128)) },
                    colorHex: String(
                        (object["colorHex"] as? String ?? AccountPalette.colors[0])
                            .prefix(16)
                    ),
                    tags: Array((object["tags"] as? [String] ?? [])
                        .prefix(20).map { String($0.prefix(32)) }),
                    proxySettings: proxy.settings,
                    forceProxy: Self.forceProxyValue(from: object)
                ))
                continue
            }
            // Skipped entry: account for what was lost. An
            // exact duplicate of an adopted account loses
            // nothing, so it is not even a skipped entry (the
            // old flag raised a recovery notice and preserved
            // list_corrupt for a complete list).
            if let entryID {
                if let adoptedRaw = adoptedRawByID[entryID] {
                    if let object,
                       NSDictionary(dictionary: object)
                           .isEqual(NSDictionary(dictionary: adoptedRaw)) {
                        continue
                    }
                    parsed.skippedEntries = true
                    parsed.hasUnrecoverableMissing = true
                } else {
                    parsed.skippedEntries = true
                    parsed.missingAccountIDs.insert(entryID)
                }
            } else {
                parsed.skippedEntries = true
                parsed.hasUnrecoverableMissing = true
            }
        }
        return parsed
    }

    /// Reads structured proxy fields, falling back to the legacy
    /// full URL. An invalid-but-configured proxy is RETAINED as
    /// an invalid endpoint (never dropped to nil): nil means
    /// "direct", so dropping it silently exposed the real IP
    /// for accounts whose proxy was merely damaged, forceProxy
    /// or not. Retained-invalid fails closed in every consumer
    /// (web view, update checker) and is named in the recovery
    /// notice. A legacy embedded password is returned for
    /// Keychain migration by the caller -- parsing alone never
    /// writes the Keychain, so reading list_prev or a backup
    /// generation cannot pair an old password with a newer
    /// endpoint already adopted from the main list.
    /// Absent forceProxy (older records) means false; a
    /// present-but-damaged value (string/number/null) must
    /// fail closed as true, never silently become direct.
    nonisolated private static func forceProxyValue(from object: [String: Any]) -> Bool {
        guard let raw = object["forceProxy"] else { return false }
        if let number = raw as? NSNumber,
           CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return true
    }

    nonisolated private static func proxySettings(
        from object: [String: Any]
    ) -> (settings: ProxySettings?, legacyPassword: String?) {
        let structuredKeys = [
            "proxyScheme", "proxyHost", "proxyPort", "proxyUsername"
        ]
        if structuredKeys.contains(where: { object[$0] != nil }) {
            // Wrong-typed fields (including JSON null) are a
            // damaged configured proxy, not an absent one:
            // retain the invalid placeholder instead of
            // inventing defaults that could load direct or
            // through a different endpoint than recorded.
            func stringField(_ key: String) -> String?? {
                guard let value = object[key] else { return .some(nil) }
                guard let string = value as? String else { return nil }
                return .some(string)
            }
            guard let schemeText = stringField("proxyScheme"),
                  let hostText = stringField("proxyHost"),
                  let usernameText = stringField("proxyUsername") else {
                return (Account.invalidProxyPlaceholder, nil)
            }
            var portValue: Int?
            var portIsDamaged = false
            if let rawPort = object["proxyPort"] {
                if let number = rawPort as? NSNumber,
                   CFGetTypeID(number as CFTypeRef)
                       != CFBooleanGetTypeID(),
                   number.doubleValue == number.doubleValue.rounded(),
                   abs(number.doubleValue) <= 1_000_000_000 {
                    portValue = number.intValue
                } else {
                    // Non-numeric, fractional or absurd port:
                    // never truncate/round it into a usable
                    // port for a different service.
                    portIsDamaged = true
                }
            }
            let structuredIsEmpty = (schemeText ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (hostText ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (usernameText ?? "").isEmpty
                && object["proxyPort"] == nil
            if !structuredIsEmpty {
                // The single stored-record validator decides:
                // a bad/missing scheme is invalid (never
                // silently http), an over-long host/username
                // is invalid (never truncated into a different
                // endpoint/credential).
                switch ProxySettings.validateStored(
                    schemeText: schemeText, host: hostText,
                    port: portIsDamaged ? 0 : portValue,
                    username: usernameText, legacy: nil
                ) {
                case .valid(let settings) where !portIsDamaged:
                    return (settings, nil)
                case .valid, .invalid:
                    return (
                        retainedInvalidProxySettings(
                            schemeText: schemeText, hostText: hostText,
                            portValue: portIsDamaged ? 0 : portValue,
                            usernameText: usernameText
                        ),
                        nil
                    )
                case .notConfigured:
                    // Unreachable given structuredIsEmpty, but
                    // fail closed rather than direct if the
                    // validator's contract ever shifts.
                    return (Account.invalidProxyPlaceholder, nil)
                }
            }
            // Structured keys present but every value empty:
            // fall through to the legacy string, which may
            // still carry the real endpoint + password.
        }
        // Present-but-wrong-typed legacy proxy (number, bool,
        // null, object) is a damaged configured proxy, exactly
        // like the structured fields above: retain invalid
        // instead of degrading to direct and leaking the IP.
        if let rawLegacy = object["proxy"],
           !(rawLegacy is String) {
            return (Account.invalidProxyPlaceholder, nil)
        }
        guard let legacy = object["proxy"] as? String, !legacy.isEmpty else {
            return (nil, nil)
        }
        guard let parsed = ProxySettings.parse(legacy),
              let settings = parsed.settings else {
            // Unparseable legacy value: retain the invalid
            // placeholder; the raw string (possibly carrying a
            // password) is dropped, never re-serialized.
            return (Account.invalidProxyPlaceholder, nil)
        }
        return (settings, parsed.password)
    }

    nonisolated private static func retainedInvalidProxySettings(
        schemeText: String?, hostText: String?,
        portValue: Int?, usernameText: String?
    ) -> ProxySettings {
        ProxySettings.retainedInvalidStored(
            schemeText: schemeText, hostText: hostText,
            portValue: portValue, usernameText: usernameText
        )
    }

    /// Tolerant decoders: damaged group/thread data degrades to
    /// empty for display, but the raw string is reported as
    /// corrupt so the caller preserves it verbatim (under a
    /// *_corrupt key) and warns -- the old silent [] was
    /// written back by the first commit, destroying the only
    /// copy. Overflow past the caps is corrupt too: the excess
    /// must not vanish silently.
    nonisolated private static func decodeWorkGroups(
        _ raw: String?
    ) -> (values: [WorkGroup], corruptRaw: String?, isCorrupt: Bool) {
        guard let raw, !raw.isEmpty else { return ([], nil, false) }
        guard raw.count <= 4 * 1024 * 1024,
              let data = raw.data(using: .utf8),
              let groups = try? JSONDecoder().decode(
                  [WorkGroup].self, from: data
              ) else {
            // Preserve even an oversized corrupt raw: the persist
            // engine archives it aside if it cannot fit in the
            // main file, instead of the first commit zeroing it.
            return ([], raw, true)
        }
        var seenGroupIDs = Set<UUID>()
        var semanticCorrupt = groups.count > 100
        let values = Array(groups.prefix(100)).compactMap { group -> WorkGroup? in
            guard seenGroupIDs.insert(group.id).inserted else {
                semanticCorrupt = true
                return nil
            }
            var group = group
            if group.memberIDs.count > 500
                || Set(group.memberIDs).count != group.memberIDs.count
                || group.name.count > 64 || group.colorHex.count > 16
                || group.tags.count > 20
                || group.tags.contains(where: { $0.count > 32 }) {
                semanticCorrupt = true
            }
            var seenMembers = Set<UUID>()
            group.memberIDs = Array(group.memberIDs.prefix(500)).filter {
                seenMembers.insert($0).inserted
            }
            group.name = String(group.name.prefix(64))
            group.colorHex = String(group.colorHex.prefix(16))
            group.tags = Array(group.tags.prefix(20).map { String($0.prefix(32)) })
            return group
        }
        return semanticCorrupt
            ? (values, raw, true)
            : (values, nil, false)
    }

    nonisolated private static func decodeMergedThreads(
        _ raw: String?
    ) -> (values: [MergedThreadRecord], corruptRaw: String?, isCorrupt: Bool) {
        guard let raw, !raw.isEmpty else { return ([], nil, false) }
        guard raw.count <= 8 * 1024 * 1024,
              let data = raw.data(using: .utf8) else {
            return ([], raw, true)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let threads = try? decoder.decode(
            [MergedThreadRecord].self, from: data
        ) else {
            return ([], raw, true)
        }
        var seenThreadIDs = Set<String>()
        var semanticCorrupt = threads.count > 1000
        let values = Array(threads.prefix(1000)).compactMap {
            record -> MergedThreadRecord? in
            guard seenThreadIDs.insert(record.id).inserted else {
                semanticCorrupt = true
                return nil
            }
            var record = record
            if record.accountName.count > 64 || record.title.count > 200
                || record.urlString.count > 2048 {
                semanticCorrupt = true
            }
            record.accountName = String(record.accountName.prefix(64))
            record.title = String(record.title.prefix(200))
            record.urlString = String(record.urlString.prefix(2048))
            return record
        }
        return semanticCorrupt
            ? (values, raw, true)
            : (values, nil, false)
    }

    private func migrateFromUserDefaults() -> Bool {
        struct LegacyAccount: Codable {
            var id: UUID
            var name: String
            var colorHex: String
        }
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: "accounts.v1"),
              data.count <= Self.maxAccountsFileSize,
              let decoded = try? JSONDecoder().decode(
                  [LegacyAccount].self, from: data
              ),
              !decoded.isEmpty else {
            return false
        }
        // Same cap as every other load path, applied to
        // adopted accounts rather than raw indices (duplicate
        // or nameless legacy entries must not push valid
        // accounts past an index cutoff, nor be adopted as
        // duplicate IDs the first commit would refuse).
        // Excess is reported, not silently dropped, and the
        // legacy keys stay until the migrated state lands
        // (pendingLegacyCleanup).
        var seenLegacyIDs = Set<UUID>()
        var legacy: [LegacyAccount] = []
        var droppedLegacy = false
        for item in decoded {
            guard seenLegacyIDs.insert(item.id).inserted,
                  !item.name.trimmingCharacters(
                      in: .whitespacesAndNewlines
                  ).isEmpty else {
                droppedLegacy = true
                continue
            }
            guard legacy.count < Self.maxStoredAccounts else {
                droppedLegacy = true
                continue
            }
            legacy.append(item)
        }
        guard !legacy.isEmpty else { return false }
        if droppedLegacy {
            recoveryNotice = t("recovered_notice")
        }
        accounts = legacy.enumerated().map { index, item in
            Account(id: item.id, seq: Int64(index + 1), name: item.name, colorHex: item.colorHex)
        }
        nextSeq = Int64(legacy.count + 1)
        if let saved = defaults.string(forKey: "selectedAccountID.v1"),
           let uuid = UUID(uuidString: saved),
           accounts.contains(where: { $0.id == uuid }) {
            selectedAccountID = uuid
        } else {
            selectedAccountID = accounts.first?.id
        }
        needsInitialPersist = true
        // Do NOT remove the legacy keys yet: until the migrated
        // state has landed in accounts.json they are the only
        // copy, and being killed in between would lose every
        // account. commit() removes them after its first
        // successful write; if that never happens, the next
        // launch simply migrates again.
        pendingLegacyCleanup = true
        return true
    }

    private func removeLegacyMigrationKeys() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "accounts.v1")
        defaults.removeObject(forKey: "selectedAccountID.v1")
        pendingLegacyCleanup = false
    }

    /// Keeps at most 5 corrupt archives (newest by mtime) and
    /// removes stale atomic-write tmp files older than a day.
    /// Without the cap every launch against a damaged file
    /// added another up-to-16MB copy forever.
    private func pruneStaleArtifacts() {
        let directory = supportDirectory
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(
                atPath: directory.path
            ) else { return }
            func modified(_ name: String) -> Date {
                let attrs = try? fm.attributesOfItem(
                    atPath: directory.appendingPathComponent(name).path
                )
                return attrs?[.modificationDate] as? Date ?? .distantPast
            }
            let corrupt = names
                .filter { $0.hasPrefix("accounts.json.corrupt.") }
                .sorted { modified($0) > modified($1) }
            for name in corrupt.dropFirst(5) {
                try? fm.removeItem(
                    at: directory.appendingPathComponent(name)
                )
            }
            let shed = names
                .filter { $0.hasPrefix("accounts.json.shed-") }
                .sorted { modified($0) > modified($1) }
            for name in shed.dropFirst(10) {
                try? fm.removeItem(
                    at: directory.appendingPathComponent(name)
                )
            }
            // Staged credential exports abandoned by a kill
            // while the result sheet was up: they hold session
            // cookies and must not linger in tmp.
            let tmpDirectory = fm.temporaryDirectory
            if let tmpNames = try? fm.contentsOfDirectory(
                atPath: tmpDirectory.path
            ) {
                for name in tmpNames
                where name.hasPrefix("musecred-export-")
                    && name.hasSuffix(".musecred") {
                    let url = tmpDirectory
                        .appendingPathComponent(name)
                    let modified = (try? fm.attributesOfItem(
                        atPath: url.path
                    )[.modificationDate] as? Date) ?? .distantPast
                    if modified
                        < Date().addingTimeInterval(-3600) {
                        try? fm.removeItem(at: url)
                    }
                }
            }
            let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
            for name in names where name.contains(".tmp-")
                && modified(name) < cutoff {
                try? fm.removeItem(
                    at: directory.appendingPathComponent(name)
                )
            }
        }
    }

    private func archiveCorruptFile(_ url: URL) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = supportDirectory.appendingPathComponent(
            "accounts.json.corrupt.\(stamp)-\(UUID().uuidString.prefix(8))"
        )
        // Copy (up to 16MB) on the persistence queue, ahead of
        // any commit job submitted after load: FIFO order proves
        // the archive lands before a write could overwrite the
        // corrupt main, without blocking launch on the copy.
        persistence.enqueueArchive(source: url, destination: destination)
        pruneStaleArtifacts()
    }

    // MARK: - Persisting

    private func currentSnapshot(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        groups candidateGroups: [WorkGroup]? = nil,
        threads candidateThreads: [MergedThreadRecord]? = nil,
        taskBoard candidateTaskBoard: Bool? = nil,
        frozen: Bool
    ) -> StateSnapshot {
        StateSnapshot(
            accounts: candidateAccounts,
            selectedID: selectedID,
            nextSeq: candidateNextSeq,
            groups: candidateGroups ?? workGroups,
            threads: candidateThreads ?? mergedThreads,
            taskBoard: candidateTaskBoard ?? taskBoardEnabled,
            themeMode: themeMode,
            languageMode: languageMode,
            autoApproveLevel: autoApproveLevel,
            liquidGlassEnabled: liquidGlassEnabled,
            lastUpdateCheckAt: lastUpdateCheckAt,
            frozen: frozen
        )
    }

    /// Pure serialization of a snapshot; runs on the persistence
    /// queue, never the main actor. `listPrev`/`listCorrupt`/
    /// groups/threads-corrupt raw are the engine's authoritative
    /// copies at job time.
    nonisolated private static func serializeState(
        snapshot: StateSnapshot,
        listPrev: String?,
        listCorrupt: String?,
        groupsCorrupt: String?,
        threadsCorrupt: String?
    ) -> (data: Data, list: String)? {
        let inner: [[String: Any]] = snapshot.accounts.map { account in
            var entry: [String: Any] = [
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
                // Sanitized URL only; the password is in the Keychain.
                "proxy": account.proxy,
                "forceProxy": account.forceProxy,
                "tags": account.tags
            ]
            if let settings = account.proxySettings {
                entry["proxyScheme"] = settings.scheme.rawValue
                entry["proxyHost"] = settings.host
                entry["proxyPort"] = NSNumber(value: settings.port)
                entry["proxyUsername"] = settings.username
            }
            return entry
        }
        guard let innerData = try? JSONSerialization.data(withJSONObject: inner),
              let listString = String(data: innerData, encoding: .utf8) else {
            return nil
        }
        var root: [String: Any] = [
            "list": listString,
            "nextId": NSNumber(value: snapshot.nextSeq),
            "currentId": snapshot.selectedID?.uuidString ?? "",
            "themeMode": snapshot.themeMode.rawValue,
            "language": snapshot.languageMode.rawValue,
            "autoApproveLevel": NSNumber(value: snapshot.autoApproveLevel),
            "autoApprove": snapshot.autoApproveLevel > 0,
            "taskBoardEnabled": snapshot.taskBoard,
            "liquidGlassEnabled": snapshot.liquidGlassEnabled,
            "lastUpdateCheckAt": NSNumber(value: snapshot.lastUpdateCheckAt)
        ]
        if let groupsData = try? JSONEncoder().encode(snapshot.groups),
           let groupsString = String(data: groupsData, encoding: .utf8) {
            root["workGroups"] = groupsString
        }
        let threadEncoder = JSONEncoder()
        threadEncoder.dateEncodingStrategy = .iso8601
        if let threadsData = try? threadEncoder.encode(snapshot.threads),
           let threadsString = String(data: threadsData, encoding: .utf8) {
            root["mergedThreads"] = threadsString
        }
        if let listPrev {
            root["list_prev"] = listPrev
        }
        if let listCorrupt {
            root["list_corrupt"] = listCorrupt
        }
        if let groupsCorrupt {
            root["workGroups_corrupt"] = groupsCorrupt
        }
        if let threadsCorrupt {
            root["mergedThreads_corrupt"] = threadsCorrupt
        }
        if snapshot.frozen {
            // Persisted freeze: this main derives from an
            // incomplete load, so no future commit (this launch
            // or later) may rotate it into the backup
            // generations until the data is provably complete
            // or the user explicitly starts fresh.
            root["backupFreeze"] = true
        }
        // Compact (no .prettyPrinted): pretty-printing roughly
        // doubles the bytes serialized, fsynced and re-parsed.
        guard let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.sortedKeys]
        ) else { return nil }
        return (data: data, list: listString)
    }

    /// Durable atomic write, persistence queue only:
    /// tmp file in the same directory -> write -> fsync file ->
    /// rename over destination -> fsync directory. The rename
    /// is only ever exposed after the content is durable, so a
    /// power loss can roll back to the old file or keep the
    /// complete new one, never a torn/empty main. (The previous
    /// version renamed first and fsynced asynchronously after,
    /// which could land a torn file as the main.)
    /// Identity of one on-disk file version. Size+mtime alone
    /// collide for a same-size rewrite with a restored mtime;
    /// device+inode+size+mtime+ctime do not (an in-place
    /// rewrite bumps ctime even when mtime is put back, and
    /// a rename-over changes the inode).
    private struct FileIdentity: Equatable {
        var device: Int64
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64

        /// Same file content version, ignoring ctime (a rename
        /// bumps ctime without touching content or mtime).
        func matchesContent(of other: FileIdentity) -> Bool {
            device == other.device && inode == other.inode
                && size == other.size
                && modifiedSeconds == other.modifiedSeconds
                && modifiedNanoseconds == other.modifiedNanoseconds
        }
    }

    nonisolated private static func fileIdentity(
        at url: URL
    ) -> FileIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileIdentity(
            device: Int64(info.st_dev),
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            changedSeconds: Int64(info.st_ctimespec.tv_sec),
            changedNanoseconds: Int64(info.st_ctimespec.tv_nsec)
        )
    }

    /// Returns the written file's identity (from the tmp file
    /// before the rename; the rename preserves inode/size/
    /// mtime) so callers can prove the file now at the
    /// destination is the one they wrote before caching it.
    @discardableResult
    nonisolated private static func atomicWrite(
        _ data: Data, to url: URL
    ) throws -> FileIdentity? {
        let fm = FileManager.default
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            guard fm.createFile(atPath: tmp.path, contents: nil) else {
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
            let identity = fileIdentity(at: tmp)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
            // A failed directory fsync means the rename itself
            // is not proven durable; surfacing it (instead of
            // the old silent swallow) lets the caller fail the
            // commit and retry, rather than report state as
            // durable that a power loss could roll back.
            try fsyncDirectory(url.deletingLastPathComponent())
            return identity
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    nonisolated private static func fsyncDirectory(
        _ directory: URL
    ) throws {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(errno)
            )
        }
        defer { close(fd) }
        guard fsync(fd) == 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(errno)
            )
        }
    }

    /// The main file as it currently sits on disk, plus whether
    /// its account list would load completely (no truncation,
    /// no skipped entries). Nil when missing/unreadable.
    private struct DiskMainSnapshot {
        var data: Data
        var list: String
        var isComplete: Bool
        var identity: FileIdentity?
    }

    /// Lightweight completeness mirror of `parseAccountList`'s
    /// entry validity without constructing accounts or touching
    /// the Keychain. Keep the two in sync.
    nonisolated private static func accountListIsComplete(_ listString: String) -> Bool {
        guard let data = listString.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return false
        }
        // Mirror parseAccountList exactly: the cap counts
        // adopted (unique, valid) accounts, not raw indices,
        // and an exact duplicate loses nothing. The old
        // raw-count check called a complete list incomplete
        // here while load adopted it whole, freezing rotation
        // in the engine for no missing data.
        var adoptedRawByID: [UUID: [String: Any]] = [:]
        for entry in rawArray {
            guard let object = entry as? [String: Any],
                  let idString = object["id"] as? String,
                  let id = UUID(uuidString: idString),
                  let name = object["name"] as? String,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            if let adoptedRaw = adoptedRawByID[id] {
                guard NSDictionary(dictionary: object)
                    .isEqual(NSDictionary(dictionary: adoptedRaw)) else {
                    return false
                }
                continue
            }
            guard adoptedRawByID.count < maxStoredAccounts else {
                return false
            }
            adoptedRawByID[id] = object
        }
        return true
    }

    /// Serial background persistence. All mutable engine state
    /// (pending list_prev/corrupt, disk snapshot cache, last
    /// rotated bytes) is touched only on `queue`, except the
    /// one-time seeding during load() before any job exists.
    /// A job that has not started yet is coalesced into its
    /// successor (full-state snapshots, last wins); drop flags
    /// carry over so a coalesced fresh-start still drops the
    /// discarded lists.
    private final class PersistenceEngine {
        let queue = DispatchQueue(
            label: "com.misskey24.muselauncher.persistence",
            qos: .userInitiated
        )
        var supportDirectory: URL?
        var onResult: ((Int, Bool) -> Void)?

        var pendingListPrev: String?
        var pendingListCorrupt: String?
        var pendingGroupsCorrupt: String?
        var pendingThreadsCorrupt: String?

        private var cachedDiskMain: (identity: FileIdentity, snapshot: DiskMainSnapshot)?
        private var lastRotatedMainData: Data?
        private var running = false
        private var queuedJob: PersistJob?

        private var mainFileURL: URL? {
            supportDirectory?.appendingPathComponent("accounts.json")
        }
        private var backupFileURLs: [URL] {
            guard let supportDirectory else { return [] }
            return [
                supportDirectory.appendingPathComponent("accounts.json.bak"),
                supportDirectory.appendingPathComponent("accounts.json.bak.1"),
                supportDirectory.appendingPathComponent("accounts.json.bak.2")
            ]
        }

        /// Clears preserved corrupt raw once a deferred
        /// background decode proved the values readable.
        /// FIFO on the persistence queue, so it lands before
        /// any commit job enqueued after it.
        func enqueueClearCorrupt(groups: Bool, threads: Bool) {
            queue.async { [self] in
                if groups { pendingGroupsCorrupt = nil }
                if threads { pendingThreadsCorrupt = nil }
            }
        }

        func enqueueArchive(source: URL, destination: URL) {
            queue.async {
                let fm = FileManager.default
                try? fm.copyItem(at: source, to: destination)
                try? fm.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: destination.path
                )
            }
        }

        func enqueue(_ job: PersistJob) {
            queue.async { [self] in
                if running {
                    var merged = job
                    if let queuedJob {
                        // Every flag of the superseded job must
                        // survive coalescing: drop flags OR
                        // (a coalesced fresh start still drops
                        // its lists/backups), while error
                        // suppression ANDs -- the merged job
                        // speaks for both, so it may stay
                        // silent only if both asked to. The old
                        // merge kept only dropListPrevCorrupt,
                        // letting a suppressed thread-scan flush
                        // swallow a user edit's save error (or
                        // a fresh start lose its backup drop).
                        merged.dropListPrevCorrupt =
                            merged.dropListPrevCorrupt
                            || queuedJob.dropListPrevCorrupt
                        merged.dropBackupGenerations =
                            merged.dropBackupGenerations
                            || queuedJob.dropBackupGenerations
                        merged.suppressSaveError =
                            merged.suppressSaveError
                            && queuedJob.suppressSaveError
                    }
                    queuedJob = merged
                    return
                }
                running = true
                var current: PersistJob? = job
                while let next = current {
                    let success = process(next)
                    let generation = next.generation
                    let callback = onResult
                    DispatchQueue.main.async {
                        callback?(generation, success)
                    }
                    current = queuedJob
                    queuedJob = nil
                }
                running = false
            }
        }

        /// One full durable write. Rotation (and the list_prev
        /// update) is skipped while frozen, on a fresh-start
        /// drop, or when the on-disk main is incomplete, so a
        /// truncated/damaged load can never overwrite the last
        /// complete backups. Engine pending state only mutates
        /// after the write lands.
        private func process(_ job: PersistJob) -> Bool {
            guard let mainFileURL else { return false }
            let snapshot = job.snapshot
            let diskMain = diskMainSnapshot(mainFileURL: mainFileURL)

            var listPrev = pendingListPrev
            var listCorrupt = pendingListCorrupt
            var groupsCorrupt = pendingGroupsCorrupt
            var threadsCorrupt = pendingThreadsCorrupt
            if job.dropListPrevCorrupt {
                listPrev = nil
                listCorrupt = nil
                groupsCorrupt = nil
                threadsCorrupt = nil
            } else if !snapshot.frozen,
                      let diskMain, diskMain.isComplete {
                // Previous good list becomes list_prev in this
                // same write; otherwise the existing list_prev
                // is preserved untouched.
                listPrev = diskMain.list
            }

            // Size self-lock guard: never write a main file the
            // loader would refuse. Shed diagnostic corrupt raw
            // first, then list_prev (the .bak generations still
            // hold complete copies); if the bare state is still
            // over the cap, fail before touching disk.
            var serialized = AccountStore.serializeState(
                snapshot: snapshot, listPrev: listPrev,
                listCorrupt: listCorrupt, groupsCorrupt: groupsCorrupt,
                threadsCorrupt: threadsCorrupt
            )
            if let current = serialized,
               current.data.count > AccountStore.maxAccountsFileSize {
                // Shed diagnostic/recovery strings only after
                // archiving each one aside; dropping them here
                // silently destroyed the only copy. If archiving
                // fails, fail the write and keep the old main.
                guard archiveShed(listCorrupt, kind: "list-corrupt"),
                      archiveShed(groupsCorrupt, kind: "groups-corrupt"),
                      archiveShed(threadsCorrupt, kind: "threads-corrupt")
                else { return false }
                listCorrupt = nil
                groupsCorrupt = nil
                threadsCorrupt = nil
                serialized = AccountStore.serializeState(
                    snapshot: snapshot, listPrev: listPrev,
                    listCorrupt: nil, groupsCorrupt: nil,
                    threadsCorrupt: nil
                )
            }
            if let current = serialized,
               current.data.count > AccountStore.maxAccountsFileSize {
                guard archiveShed(listPrev, kind: "list-prev") else {
                    return false
                }
                listPrev = nil
                serialized = AccountStore.serializeState(
                    snapshot: snapshot, listPrev: nil,
                    listCorrupt: nil, groupsCorrupt: nil,
                    threadsCorrupt: nil
                )
            }
            guard let serialized,
                  serialized.data.count <= AccountStore.maxAccountsFileSize
            else { return false }

            if let supportDirectory {
                try? FileManager.default.createDirectory(
                    at: supportDirectory,
                    withIntermediateDirectories: true
                )
            }
            // Fresh start: move the backup generations aside
            // BEFORE the fresh main lands, so no crash point
            // leaves abandoned accounts in a .bak slot a later
            // recovery would resurrect. They are deleted once
            // the fresh main is durable; if the write fails
            // they are moved back, so a failed fresh start
            // loses nothing. (Renamed copies carry the
            // accounts.json.corrupt. prefix: never a recovery
            // source, pruned with the other corrupt archives
            // if deletion itself fails.)
            var archivedBackups: [(archive: URL, slot: URL)] = []
            if job.dropBackupGenerations {
                do {
                    archivedBackups = try archiveBackupGenerationsAside()
                } catch {
                    restoreArchivedBackups(archivedBackups)
                    return false
                }
            }
            // Write dedupe: identical bytes already on disk skip
            // rotation and fsync entirely. A backup drop above
            // still runs (and is finalized below) even when
            // the main bytes need no write.
            var writtenIdentity = diskMain?.identity
            if diskMain?.data != serialized.data {
                do {
                    if !snapshot.frozen, !job.dropListPrevCorrupt,
                       !job.dropBackupGenerations,
                       let diskMain, diskMain.isComplete {
                        try rotateBackups(replacingWith: diskMain.data)
                    }
                    writtenIdentity = try AccountStore.atomicWrite(
                        serialized.data, to: mainFileURL
                    )
                } catch {
                    restoreArchivedBackups(archivedBackups)
                    return false
                }
            }
            if job.dropBackupGenerations {
                // Fresh main is durable; the abandoned
                // generations may now go. A deletion failure
                // cannot resurrect them (they no longer sit
                // in .bak slots), so it does not fail the
                // commit -- pruneStaleArtifacts caps them.
                for entry in archivedBackups {
                    try? FileManager.default.removeItem(
                        at: entry.archive
                    )
                }
                if let supportDirectory {
                    try? AccountStore.fsyncDirectory(supportDirectory)
                }
                lastRotatedMainData = nil
            }
            pendingListPrev = listPrev
            pendingListCorrupt = listCorrupt
            pendingGroupsCorrupt = groupsCorrupt
            pendingThreadsCorrupt = threadsCorrupt
            cacheDiskMainSnapshot(
                DiskMainSnapshot(
                    data: serialized.data, list: serialized.list,
                    isComplete: true, identity: writtenIdentity
                ),
                mainFileURL: mainFileURL
            )
            return true
        }

        /// Archives a string shed for size under a content-hash
        /// name (idempotent across retries). False only when the
        /// archive write itself failed.
        private func archiveShed(_ value: String?, kind: String) -> Bool {
            guard let value, !value.isEmpty else { return true }
            guard let supportDirectory else { return false }
            let digest = SHA256.hash(data: Data(value.utf8))
                .map { String(format: "%02x", $0) }.joined()
            let url = supportDirectory.appendingPathComponent(
                "accounts.json.shed-\(kind)-\(digest.prefix(16))"
            )
            if FileManager.default.fileExists(atPath: url.path) {
                return true
            }
            do {
                try FileManager.default.createDirectory(
                    at: supportDirectory,
                    withIntermediateDirectories: true
                )
                try AccountStore.atomicWrite(Data(value.utf8), to: url)
                return true
            } catch {
                return false
            }
        }

        /// Renames every existing backup generation to a
        /// corrupt-archive name (fresh start). On any failure
        /// the ones already moved are moved back before
        /// throwing, so the caller never sees a half-dropped
        /// set. Directory fsync proves the renames durable.
        private func archiveBackupGenerationsAside(
        ) throws -> [(archive: URL, slot: URL)] {
            guard let supportDirectory else {
                throw CocoaError(.fileWriteUnknown)
            }
            let fm = FileManager.default
            var moved: [(archive: URL, slot: URL)] = []
            do {
                for (index, slot) in backupFileURLs.enumerated()
                where fm.fileExists(atPath: slot.path) {
                    let archive = supportDirectory
                        .appendingPathComponent(
                            "accounts.json.corrupt.startfresh-"
                                + "\(Int(Date().timeIntervalSince1970))-"
                                + "\(UUID().uuidString.prefix(8))-\(index)"
                        )
                    try fm.moveItem(at: slot, to: archive)
                    moved.append((archive: archive, slot: slot))
                }
                try AccountStore.fsyncDirectory(supportDirectory)
            } catch {
                restoreArchivedBackups(moved)
                throw error
            }
            return moved
        }

        private func restoreArchivedBackups(
            _ archived: [(archive: URL, slot: URL)]
        ) {
            let fm = FileManager.default
            for entry in archived
            where fm.fileExists(atPath: entry.archive.path)
                && !fm.fileExists(atPath: entry.slot.path) {
                try? fm.moveItem(at: entry.archive, to: entry.slot)
            }
            if !archived.isEmpty, let supportDirectory {
                try? AccountStore.fsyncDirectory(supportDirectory)
            }
        }

        private func cacheDiskMainSnapshot(
            _ snapshot: DiskMainSnapshot, mainFileURL: URL
        ) {
            // Cache only when the file now at the destination
            // is provably the version the snapshot describes
            // (same inode/size/mtime as written or read): a
            // same-size external replacement between write
            // and stat must not poison the cache.
            guard let expected = snapshot.identity,
                  let current = AccountStore.fileIdentity(
                      at: mainFileURL
                  ),
                  current.matchesContent(of: expected),
                  current.size == Int64(snapshot.data.count) else {
                cachedDiskMain = nil
                return
            }
            var stored = snapshot
            stored.identity = current
            cachedDiskMain = (identity: current, snapshot: stored)
        }

        private func diskMainSnapshot(
            mainFileURL: URL
        ) -> DiskMainSnapshot? {
            let identity = AccountStore.fileIdentity(at: mainFileURL)
            if let identity,
               identity.size > Int64(AccountStore.maxAccountsFileSize) {
                cachedDiskMain = nil
                return nil
            }
            // Full identity key (device/inode/size/mtime/ctime),
            // not size+mtime: a same-size rewrite with a
            // restored mtime previously returned the stale
            // snapshot, so dedupe could skip a needed write
            // and rotation/list_prev used bytes no longer on
            // disk.
            if let identity, let cached = cachedDiskMain,
               cached.identity == identity {
                return cached.snapshot
            }
            guard let data = AccountStore.boundedRead(
                      mainFileURL,
                      limit: AccountStore.maxAccountsFileSize
                  ),
                  let root = try? JSONSerialization.jsonObject(with: data)
                      as? [String: Any],
                  let list = root["list"] as? String else {
                cachedDiskMain = nil
                return nil
            }
            // Re-stat after the read: only cache when the file
            // did not change under the read.
            let identityAfter = AccountStore.fileIdentity(
                at: mainFileURL
            )
            let stableIdentity = identityAfter == identity
                && identity?.size == Int64(data.count)
                ? identity : nil
            let snapshot = DiskMainSnapshot(
                data: data,
                list: list,
                isComplete: AccountStore.accountListIsComplete(list),
                identity: stableIdentity
            )
            if let stableIdentity {
                cachedDiskMain = (
                    identity: stableIdentity, snapshot: snapshot
                )
            } else {
                cachedDiskMain = nil
            }
            return snapshot
        }

        /// Shifts backup generations one step older (.bak ->
        /// .bak.1 -> .bak.2, dropping the oldest) and installs
        /// the previous disk main as the new .bak by independent
        /// durable copy -- never a hard link: a shared inode
        /// meant any in-place damage to the main file poisoned
        /// the newest backup with it. A generation whose
        /// predecessor is missing is kept, so gaps never destroy
        /// the oldest surviving copy. Throws before the main
        /// file is touched if any step fails.
        private func rotateBackups(replacingWith diskMainData: Data) throws {
            let fm = FileManager.default
            let urls = backupFileURLs
            guard let newest = urls.first else { return }
            // Already rotated for this exact disk main --
            // proven by content, not only the in-memory flag,
            // so a relaunch after the main write failed does
            // not shift the generations a second time.
            if AccountStore.fileIdentity(at: newest)?.size
                    == Int64(diskMainData.count),
               let existing = AccountStore.boundedRead(
                   newest, limit: diskMainData.count
               ),
               existing == diskMainData {
                lastRotatedMainData = diskMainData
                return
            }
            if lastRotatedMainData == diskMainData,
               fm.fileExists(atPath: newest.path) {
                return
            }
            // Newest slot empty: either no backup exists yet,
            // a gap, or a previous rotation shifted the
            // generations and then failed installing the new
            // newest. In every case installing diskMainData
            // as .bak without shifting preserves .bak.1/.bak.2
            // in correct age order; shifting again (the old
            // retry behaviour) destroyed a generation.
            guard fm.fileExists(atPath: newest.path) else {
                try AccountStore.atomicWrite(diskMainData, to: newest)
                if let directory = supportDirectory {
                    try AccountStore.fsyncDirectory(directory)
                }
                lastRotatedMainData = diskMainData
                return
            }
            for index in stride(from: urls.count - 1, through: 1, by: -1) {
                let source = urls[index - 1]
                let destination = urls[index]
                guard fm.fileExists(atPath: source.path) else { continue }
                // Atomic rename-over, never remove-then-move: a
                // crash between remove and move left that
                // generation missing entirely. A failure
                // part-way is retry-safe: moved sources leave
                // gaps the next attempt simply completes, and
                // the empty-newest case above covers failure
                // after both shifts.
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(
                        destination, withItemAt: source
                    )
                } else {
                    try fm.moveItem(at: source, to: destination)
                }
            }
            try AccountStore.atomicWrite(diskMainData, to: newest)
            if let directory = supportDirectory {
                try AccountStore.fsyncDirectory(directory)
            }
            lastRotatedMainData = diskMainData
        }
    }

    /// Validates and publishes a candidate state, then persists
    /// it durably on the background queue (see the pipeline
    /// comment at the top of this type). Returns false without
    /// publishing when validation fails; the completion, when
    /// given, is invoked exactly once on the main actor --
    /// immediately with false for a validation failure, later
    /// with the durable outcome otherwise.
    ///
    /// While `loadFailure` is set the in-memory state is an
    /// empty placeholder, so every commit except the explicit
    /// fresh start is refused before touching disk: it must
    /// never overwrite the damaged main or rotate the empty
    /// state through the backups. The refusal is silent (no
    /// save-error alert over the failure screen).
    /// `clearBackupFreeze` is only for the user's explicit
    /// fresh start or acceptance of the current list.
    @discardableResult
    private func commit(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        groups candidateGroups: [WorkGroup]? = nil,
        threads candidateThreads: [MergedThreadRecord]? = nil,
        taskBoard candidateTaskBoard: Bool? = nil,
        clearBackupFreeze: Bool = false,
        allowLoadFailureOverwrite: Bool = false,
        dropListPrevCorrupt: Bool = false,
        dropBackupGenerations: Bool = false,
        suppressSaveError: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        if loadFailure != nil, !allowLoadFailureOverwrite {
            completion?(false)
            return false
        }
        guard candidateAccounts.count <= Self.maxStoredAccounts else {
            saveError = accountLimitMessage()
            completion?(false)
            return false
        }
        guard candidateNextSeq >= 1,
              candidateNextSeq <= Self.maxSeq + 1,
              candidateAccounts.allSatisfy({ $0.seq >= 0 && $0.seq <= Self.maxSeq })
        else {
            saveError = t("save_failed")
            completion?(false)
            return false
        }
        var seen = Set<UUID>()
        for account in candidateAccounts {
            guard seen.insert(account.id).inserted,
                  !account.name.trimmingCharacters(
                      in: .whitespacesAndNewlines
                  ).isEmpty else {
                saveError = t("save_failed")
                completion?(false)
                return false
            }
        }
        // A legacy embedded password that has not landed in the
        // Keychain yet exists only in the on-disk file; writing
        // the sanitized form now would destroy it. Migrate
        // first, refuse the commit while migration fails.
        if !pendingLegacyProxyPasswords.isEmpty {
            // Do not prune pending entries for accounts this
            // candidate deletes yet: if the commit fails and
            // rolls back, the account returns and its legacy
            // password must still be pending, not lost. Pruning
            // happens on durable success (handlePersistResult).
            let surviving = Set(candidateAccounts.map(\.id))
            migrateLegacyProxyPasswords(only: surviving)
            if pendingLegacyProxyPasswords.keys.contains(where: {
                surviving.contains($0)
            }) {
                saveError = t("proxy_password_save_failed")
                completion?(false)
                return false
            }
        }

        if candidateGroups != nil || candidateThreads != nil {
            groupsThreadsTouched = true
        }
        let frozen = backupRotationFrozen && !clearBackupFreeze
        let snapshot = currentSnapshot(
            accounts: candidateAccounts, selectedID: selectedID,
            nextSeq: candidateNextSeq,
            groups: candidateGroups, threads: candidateThreads,
            taskBoard: candidateTaskBoard, frozen: frozen
        )
        latestGeneration += 1
        let job = PersistJob(
            generation: latestGeneration, snapshot: snapshot,
            dropListPrevCorrupt: dropListPrevCorrupt,
            dropBackupGenerations: dropBackupGenerations,
            suppressSaveError: suppressSaveError
        )
        inFlightJobs[job.generation] = job
        if let completion {
            commitCompletions.append((job.generation, completion))
        }

        // Publish only real changes: a settings-only persist
        // used to fire objectWillChange half a dozen times with
        // equal values, re-rendering every observer.
        if accounts != candidateAccounts { accounts = candidateAccounts }
        if selectedAccountID != selectedID { selectedAccountID = selectedID }
        nextSeq = snapshot.nextSeq
        if let candidateGroups, workGroups != candidateGroups {
            workGroups = candidateGroups
        }
        if let candidateThreads, mergedThreads != candidateThreads {
            mergedThreads = candidateThreads
        }
        if let candidateTaskBoard, taskBoardEnabled != candidateTaskBoard {
            taskBoardEnabled = candidateTaskBoard
        }
        if backupRotationFrozen != frozen { backupRotationFrozen = frozen }
        // This job already carries the current mergedThreads,
        // so a debounced scan flush would only rewrite the same
        // state. On failure the rollback restores durable
        // records; scan data is rediscoverable by design.
        pendingThreadScanCommit?.cancel()
        pendingThreadScanCommit = nil

        persistence.enqueue(job)
        return true
    }

    private func handlePersistResult(generation: Int, success: Bool) {
        // A result at or below the durable generation was already
        // superseded by a newer durable snapshot; acting on it
        // again could mirror an optimistic selection or resolve
        // completions twice.
        guard generation > durableGeneration else { return }
        if success {
            durableGeneration = generation
            if let job = inFlightJobs[generation] {
                durableSnapshot = job.snapshot
            }
            inFlightJobs = inFlightJobs.filter { $0.key > generation }
            if let durableSnapshot {
                let durableIDs = Set(durableSnapshot.accounts.map(\.id))
                pendingLegacyProxyPasswords =
                    pendingLegacyProxyPasswords.filter {
                        durableIDs.contains($0.key)
                    }
            }
            // Mirror only when this is still the newest job: the
            // published selection may belong to a newer optimistic
            // commit that has not landed (and may roll back).
            if generation == latestGeneration {
                persistLightweightCurrentID(selectedAccountID)
            }
            if pendingLegacyCleanup {
                removeLegacyMigrationKeys()
            }
            let ready = commitCompletions.filter { $0.generation <= generation }
            commitCompletions.removeAll { $0.generation <= generation }
            ready.forEach { $0.handler(true) }
            drainDeferredProxyReconciles()
            return
        }
        // Failure of a superseded job: a newer full-state job is
        // queued/running and decides the outcome; completions
        // keep waiting for it.
        guard generation == latestGeneration else {
            inFlightJobs.removeValue(forKey: generation)
            return
        }
        // Silent only when every job this failure rolls back
        // asked to be silent: checking just the latest let a
        // suppressed background flush queued behind a user
        // edit swallow that edit's save error.
        let suppress = !inFlightJobs.isEmpty
            && inFlightJobs.values.allSatisfy(\.suppressSaveError)
        inFlightJobs.removeAll()
        rollbackToDurable()
        if !suppress {
            saveError = t("save_failed")
        }
        let ready = commitCompletions
        commitCompletions.removeAll()
        ready.forEach { $0.handler(false) }
        drainDeferredProxyReconciles()
    }

    /// Re-runs reconciliations deferred while a commit was
    /// in flight, once the pipeline is empty. Handlers above
    /// may have started a new commit; then the IDs stay
    /// deferred for that commit's settle.
    private func drainDeferredProxyReconciles() {
        guard inFlightJobs.isEmpty,
              !deferredProxyReconcileIDs.isEmpty else { return }
        let ids = deferredProxyReconcileIDs
        deferredProxyReconcileIDs = []
        for id in ids {
            guard let account = accounts.first(
                where: { $0.id == id }
            ) else { continue }
            if reconcileProxyTransaction(for: account) == .noMarker {
                ProxyCredentialStore.liftBlockIfReadable(for: id)
            }
        }
    }

    /// Restores the last durable snapshot after the latest job
    /// failed, so the UI never keeps showing unpersisted state.
    /// A selection switch made after the failed job was queued
    /// (lightweight, no commit) survives when it names a
    /// durable account.
    private func rollbackToDurable() {
        guard let durable = durableSnapshot else { return }
        let currentSelection = selectedAccountID
        // Proxy-relevant difference between the optimistically
        // published state and the durable state being restored.
        // The optimistic edit already bumped proxyRevision, so
        // live pages were rebuilt under the new endpoint (or
        // direct, when the edit removed the proxy); restoring
        // `accounts` alone never rebuilds them, and they would
        // keep loading through the rolled-back configuration --
        // including direct, leaking the real IP. Bump again
        // after the restore so pages tear down and rebuild
        // under the durable endpoint. Password reconciliation
        // runs in the commit completions right after this, in
        // the same main-actor turn, before SwiftUI delivers
        // the revision change; a failed reconciliation blocks
        // the password instead of pairing it with this endpoint.
        func proxySignature(
            _ list: [Account]
        ) -> [UUID: String] {
            // uniquingKeysWith, never uniqueKeysWithValues: a
            // duplicate ID slipping past load/commit validation
            // must degrade to a signature, not trap on rollback.
            Dictionary(
                list.map { account in
                    (
                        account.id,
                        "\(String(describing: account.proxySettings))"
                            + "|\(account.forceProxy)"
                    )
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
        let optimisticSignatures = proxySignature(accounts)
        let durableSignatures = proxySignature(durable.accounts)
        let proxyStateChanged = optimisticSignatures
            != durableSignatures
        // Accounts whose proxy pairing the rollback changes
        // (edited, added optimistically, or resurrected):
        // their in-flight update checks / proxy tests
        // snapshotted the optimistic pairing and must not
        // finish through it.
        let proxyChangedIDs = Set(optimisticSignatures.keys)
            .union(durableSignatures.keys)
            .filter {
                optimisticSignatures[$0] != durableSignatures[$0]
            }
        if accounts != durable.accounts { accounts = durable.accounts }
        if let currentSelection,
           durable.accounts.contains(where: { $0.id == currentSelection }) {
            selectedAccountID = currentSelection
        } else {
            selectedAccountID = durable.selectedID
        }
        nextSeq = durable.nextSeq
        if workGroups != durable.groups { workGroups = durable.groups }
        if mergedThreads != durable.threads {
            mergedThreads = durable.threads
        }
        if taskBoardEnabled != durable.taskBoard {
            taskBoardEnabled = durable.taskBoard
        }
        if themeMode != durable.themeMode { themeMode = durable.themeMode }
        if languageMode != durable.languageMode {
            languageMode = durable.languageMode
        }
        if autoApproveLevel != durable.autoApproveLevel {
            autoApproveLevel = durable.autoApproveLevel
        }
        if liquidGlassEnabled != durable.liquidGlassEnabled {
            liquidGlassEnabled = durable.liquidGlassEnabled
        }
        lastUpdateCheckAt = durable.lastUpdateCheckAt
        if backupRotationFrozen != durable.frozen {
            backupRotationFrozen = durable.frozen
        }
        let durableIDs = Set(durable.accounts.map(\.id))
        loginStates = loginStates.filter { durableIDs.contains($0.key) }
        persistLightweightCurrentID(selectedAccountID)
        if proxyStateChanged {
            cancelProxyBoundWork(for: proxyChangedIDs)
            proxyRevision += 1
        }
    }

    @discardableResult
    private func persist() -> Bool {
        commit(accounts: accounts, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    // MARK: - Proxy password transactions
    //
    // The Keychain password and accounts.json endpoint are two
    // stores with no shared atomicity. Every password+endpoint
    // change therefore writes a transaction marker (Keychain,
    // same protection class as the password itself) BEFORE
    // touching the password, and deletes it only after the
    // config commit is durable. A crash anywhere in between is
    // reconciled at load (and after a rolled-back commit):
    // whichever side landed, the pair is restored to a
    // consistent old or new state -- a new password is never
    // left paired with the old host, nor an old password with
    // the new host. An ambiguous state (neither side matches)
    // clears the password and warns by account name.

    private struct ProxyTransaction: Codable {
        /// Identity of this marker instance. A password-only
        /// edit reuses the same endpoint hashes as the edit
        /// before it, so target-hash matching alone let an
        /// older commit's completion delete a newer edit's
        /// marker; finish/clear must match this ID. Optional
        /// only so markers written before it existed decode.
        var id: UUID?
        var oldEndpointHash: String
        var targetEndpointHash: String
        var oldPassword: String
        var newPassword: String
        /// False when the old password could not be read and
        /// the user explicitly re-entered a replacement: the
        /// rollback target password is then unknown, and a
        /// rolled-back commit must block the account instead
        /// of "restoring" an invented empty password over the
        /// real one. Absent on older markers = known.
        var oldPasswordKnown: Bool?
        /// Every consistent endpoint/password state this marker
        /// chain passed through, oldest first. Two queued edits
        /// (A->B->C, or password-only 0->1->2 on one endpoint)
        /// cannot be reconciled from old/target alone: an
        /// intermediate durable state (B/1) is neither, and a
        /// password-only rollback looks exactly like a landed
        /// target. Checkpoints plus the explicit rolled-back
        /// flag below disambiguate both. Optional for markers
        /// written before checkpoints existed.
        var checkpoints: [Checkpoint]?

        struct Checkpoint: Codable, Equatable {
            var endpointHash: String
            var password: String
            var passwordKnown: Bool
        }

        var resolvedCheckpoints: [Checkpoint] {
            if let checkpoints, !checkpoints.isEmpty {
                return checkpoints
            }
            var result = [Checkpoint(
                endpointHash: oldEndpointHash,
                password: oldPassword,
                passwordKnown: oldPasswordKnown ?? true
            )]
            let target = Checkpoint(
                endpointHash: targetEndpointHash,
                password: newPassword,
                passwordKnown: true
            )
            if result.last != target { result.append(target) }
            return result
        }
    }

    /// Marker read with failure kept distinct from absence:
    /// treating an unreadable/corrupt marker as "no marker"
    /// let reconciliation skip a possibly mispaired password,
    /// and let a new edit overwrite the only rollback record.
    private enum ProxyTransactionLoad {
        case none
        case marker(ProxyTransaction)
        case unreadable
    }

    enum ProxyReconcileOutcome {
        case noMarker
        /// Pair proven consistent (or restored); marker gone
        /// or provably redundant.
        case reconciled
        /// Ambiguous pairing; password cleared and warned.
        case clearedAmbiguous
        /// Could not prove/restore the pairing. The marker is
        /// kept and the password is blocked (fail-closed)
        /// until a retry reconciles or the user re-enters it.
        case failed
    }

    nonisolated private static let proxyTransactionService =
        "com.misskey24.muselauncher.proxy-password-txn"

    /// Serializes every marker read-modify-write. Begin runs
    /// on detached import preparation while finish/reconcile
    /// run on the main actor; without this, a finish rebase
    /// could load a marker, a concurrent begin chain a newer
    /// edit onto it, and the rebase save then overwrite the
    /// newer marker -- losing its rollback record. Internal
    /// load/save helpers stay unlocked; only the public
    /// operations take the queue, and none of them calls
    /// another, so sync cannot deadlock.
    nonisolated private static let proxyTransactionQueue =
        DispatchQueue(
            label: "com.misskey24.muselauncher.proxy-transaction"
        )

    nonisolated private static func withProxyTransactionLock<T>(
        _ body: () -> T
    ) -> T {
        proxyTransactionQueue.sync(execute: body)
    }

    /// Endpoint identity stored in transaction-marker
    /// checkpoints. Length-prefixed fields under a versioned
    /// domain tag (same shape as the proxy fingerprint):
    /// the old "|"-joined form let distinct endpoints
    /// collide -- host "a|443" + port 1 + username "u" vs
    /// host "a" + port 443 + username "1|u" hashed alike --
    /// so a marker could prove a password pairing for an
    /// endpoint it was never written for. Length prefixes
    /// make the encoding injective for any field contents.
    nonisolated private static func endpointHash(_ settings: ProxySettings?) -> String {
        guard let settings else { return "none" }
        let fields = [
            settings.scheme.rawValue,
            settings.host.lowercased(),
            String(settings.port),
            settings.username
        ]
        let material = "proxy-endpoint-v2|"
            + fields.map { "\($0.utf8.count):\($0)" }
                .joined(separator: "|")
        return SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Pre-v2 endpoint hash, accepted only when matching a
    /// checkpoint an older build already wrote into a
    /// marker: without it, upgrading mid-transaction made
    /// every checkpoint mismatch the adopted endpoint and
    /// reconciliation cleared the password as ambiguous.
    /// New markers/checkpoints always store the v2 hash, so
    /// the legacy form (and its collision ambiguity, which
    /// pre-existing markers already carried) ages out with
    /// the last unfinished old marker instead of being
    /// written again.
    nonisolated private static func legacyEndpointHash(
        _ settings: ProxySettings?
    ) -> String {
        guard let settings else { return "none" }
        let material = "\(settings.scheme.rawValue)|"
            + "\(settings.host.lowercased())|\(settings.port)|"
            + settings.username
        return SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Every hash a stored checkpoint may legitimately hold
    /// for this endpoint: the current v2 hash, plus the
    /// legacy hash for checkpoints written before v2.
    nonisolated private static func endpointHashes(
        _ settings: ProxySettings?
    ) -> Set<String> {
        [endpointHash(settings), legacyEndpointHash(settings)]
    }

    nonisolated private static func loadProxyTransaction(
        for accountID: UUID
    ) -> ProxyTransactionLoad {
        switch KeychainHelper.loadResult(
            account: accountID.uuidString,
            service: proxyTransactionService
        ) {
        case .notFound:
            return .none
        case .failed:
            return .unreadable
        case .found(let data):
            guard let transaction = try? JSONDecoder().decode(
                ProxyTransaction.self, from: data
            ) else {
                return .unreadable
            }
            return .marker(transaction)
        }
    }

    /// Writes the marker, chaining onto an earlier unfinished
    /// transaction for the same account: the rollback target
    /// stays the original endpoint/password, only the target
    /// moves, so rolling back two queued edits restores the
    /// state before both. Returns the marker ID, or nil when
    /// no marker was written.
    ///
    /// An existing marker that cannot be read, or that does
    /// not chain onto the current endpoint/password, is never
    /// silently overwritten: it is the only rollback record
    /// for a possibly mispaired password, and replacing it
    /// would legitimize that pairing as the new "old" state.
    /// The one exception is `allowReplacingUnchainedMarker`,
    /// set only when the user explicitly re-entered the
    /// password to establish a fresh pairing knowingly.
    @discardableResult
    nonisolated static func beginProxyTransaction(
        accountID: UUID,
        oldSettings: ProxySettings?,
        oldPassword: String,
        oldPasswordKnown: Bool = true,
        newSettings: ProxySettings?,
        newPassword: String,
        allowReplacingUnchainedMarker: Bool = false
    ) -> UUID? {
        withProxyTransactionLock {
            beginProxyTransactionLocked(
                accountID: accountID, oldSettings: oldSettings,
                oldPassword: oldPassword,
                oldPasswordKnown: oldPasswordKnown,
                newSettings: newSettings, newPassword: newPassword,
                allowReplacingUnchainedMarker:
                    allowReplacingUnchainedMarker
            )
        }
    }

    nonisolated private static func beginProxyTransactionLocked(
        accountID: UUID,
        oldSettings: ProxySettings?,
        oldPassword: String,
        oldPasswordKnown: Bool,
        newSettings: ProxySettings?,
        newPassword: String,
        allowReplacingUnchainedMarker: Bool
    ) -> UUID? {
        let current = ProxyTransaction.Checkpoint(
            endpointHash: endpointHash(oldSettings),
            password: oldPassword,
            passwordKnown: oldPasswordKnown
        )
        let target = ProxyTransaction.Checkpoint(
            endpointHash: endpointHash(newSettings),
            password: newPassword,
            passwordKnown: true
        )
        var checkpoints = [current]
        switch loadProxyTransaction(for: accountID) {
        case .none:
            break
        case .unreadable:
            guard allowReplacingUnchainedMarker else { return nil }
        case .marker(let existing):
            let existingCheckpoints = existing.resolvedCheckpoints
            // Chainable when the current state is one of the
            // marker's consistent checkpoints. An unreadable
            // current password chains by endpoint alone; the
            // checkpoint supplies the rollback password.
            let currentHashes = endpointHashes(oldSettings)
            let matchIndex = existingCheckpoints.lastIndex {
                currentHashes.contains($0.endpointHash)
                    && (!oldPasswordKnown
                        || !$0.passwordKnown
                        || $0.password == oldPassword)
            }
            if let matchIndex {
                checkpoints = Array(
                    existingCheckpoints.prefix(matchIndex + 1)
                )
                // The matched checkpoint is authoritative for
                // the current password when this edit could not
                // read it.
                if !oldPasswordKnown {
                    checkpoints[matchIndex].passwordKnown =
                        existingCheckpoints[matchIndex].passwordKnown
                    checkpoints[matchIndex].password =
                        existingCheckpoints[matchIndex].password
                }
            } else {
                guard allowReplacingUnchainedMarker else {
                    return nil
                }
            }
        }
        if checkpoints.last != target {
            checkpoints.append(target)
        }
        guard let first = checkpoints.first,
              let last = checkpoints.last else { return nil }
        let transaction = ProxyTransaction(
            id: UUID(),
            oldEndpointHash: first.endpointHash,
            targetEndpointHash: last.endpointHash,
            oldPassword: first.password,
            newPassword: last.password,
            oldPasswordKnown: first.passwordKnown,
            checkpoints: checkpoints
        )
        guard let data = try? JSONEncoder().encode(transaction),
              KeychainHelper.save(
                  data, account: accountID.uuidString,
                  service: proxyTransactionService
              ) else {
            return nil
        }
        return transaction.id
    }

    /// Deletes the marker once the target state is durable --
    /// only the exact marker this edit wrote. A newer edit's
    /// marker (same endpoint hashes, different ID) and an
    /// unreadable marker are both left for reconciliation.
    nonisolated static func finishProxyTransaction(
        accountID: UUID, markerID: UUID?,
        durableSettings: ProxySettings? = nil,
        durablePassword: String? = nil
    ) {
        withProxyTransactionLock {
            finishProxyTransactionLocked(
                accountID: accountID, markerID: markerID,
                durableSettings: durableSettings,
                durablePassword: durablePassword
            )
        }
    }

    nonisolated private static func finishProxyTransactionLocked(
        accountID: UUID, markerID: UUID?,
        durableSettings: ProxySettings?,
        durablePassword: String?
    ) {
        guard let markerID,
              case .marker(var existing) = loadProxyTransaction(
                  for: accountID
              )
        else { return }
        if existing.id == markerID {
            // A failed delete is not fatal (next load's
            // reconciliation re-proves the pairing and
            // retries), but it must not be silent.
            if !KeychainHelper.delete(
                account: accountID.uuidString,
                service: proxyTransactionService
            ) {
                NSLog("MuseLauncher: proxy marker delete failed; reconciliation will retry")
            }
            return
        }
        // A newer edit chained onto this one: rebase its marker
        // onto the state that just became durable, dropping
        // earlier checkpoints. Without this, rolling the newer
        // edit back restored the state before *both* edits (or
        // cleared the password as ambiguous) instead of the
        // intermediate durable pairing.
        guard let durablePassword else { return }
        let durable = ProxyTransaction.Checkpoint(
            endpointHash: endpointHash(durableSettings),
            password: durablePassword,
            passwordKnown: true
        )
        let checkpoints = existing.resolvedCheckpoints
        // Match by endpoint identity, not checkpoint
        // equality: a checkpoint chained from a pre-v2
        // marker holds the legacy endpoint hash for this
        // same durable pairing.
        let durableHashes = endpointHashes(durableSettings)
        guard let index = checkpoints.lastIndex(where: {
                  durableHashes.contains($0.endpointHash)
                      && $0.password == durable.password
                      && $0.passwordKnown == durable.passwordKnown
              }),
              index > 0 else { return }
        let rebased = Array(checkpoints.dropFirst(index))
        guard let first = rebased.first, let last = rebased.last
        else { return }
        existing.oldEndpointHash = first.endpointHash
        existing.oldPassword = first.password
        existing.oldPasswordKnown = first.passwordKnown
        existing.targetEndpointHash = last.endpointHash
        existing.newPassword = last.password
        existing.checkpoints = rebased
        // Rebase write failure must not be silent: retry once.
        // If both fail the pre-rebase marker stays in Keychain,
        // whose checkpoint chain still contains the durable
        // pairing, so reconciliation remains safe (it may roll
        // back one edit further, never to a mismatched pair).
        guard let data = try? JSONEncoder().encode(existing) else {
            NSLog("MuseLauncher: proxy marker rebase encode failed")
            return
        }
        if !KeychainHelper.save(
            data, account: accountID.uuidString,
            service: proxyTransactionService
        ), !KeychainHelper.save(
            data, account: accountID.uuidString,
            service: proxyTransactionService
        ) {
            NSLog("MuseLauncher: proxy marker rebase save failed; keeping pre-rebase marker")
        }
    }

    /// Unconditional marker delete, for cleanup paths that
    /// have already proven the password itself is gone
    /// (deleted/rolled-back-new account): the marker holds
    /// password copies and must not outlive the account.
    /// Callers that have not proven that must not use this.
    @discardableResult
    nonisolated static func clearProxyTransaction(accountID: UUID) -> Bool {
        withProxyTransactionLock {
            KeychainHelper.delete(
                account: accountID.uuidString,
                service: proxyTransactionService
            )
        }
    }

    /// Deletes the marker only if it is still the instance
    /// that was reconciled. Load-check-delete under the
    /// marker lock, so a concurrent begin cannot slip a
    /// newer marker between the check and the delete.
    @discardableResult
    nonisolated private static func clearProxyTransaction(
        accountID: UUID, ifMarkerID markerID: UUID?
    ) -> Bool {
        withProxyTransactionLock {
            guard case .marker(let existing) = loadProxyTransaction(
                      for: accountID
                  ),
                  existing.id == markerID
            else { return false }
            return KeychainHelper.delete(
                account: accountID.uuidString,
                service: proxyTransactionService
            )
        }
    }

    /// Reconciles one account's marker against the adopted
    /// endpoint and the stored password.
    ///
    /// Fail-closed throughout: an unreadable marker or
    /// password, a failed restore/clear write, or an unknown
    /// rollback password keeps the marker and blocks the
    /// password (see ProxyCredentialStore.blockedAccountIDs)
    /// instead of guessing. In particular a failed password
    /// read is never treated as "" -- the old code could
    /// classify it as the empty old password and then delete
    /// the marker, leaving the real (possibly mispaired)
    /// password in place and unrecorded. The marker is
    /// deleted only once the pairing is proven consistent or
    /// the password is proven cleared.
    @discardableResult
    private func reconcileProxyTransaction(
        for account: Account, rolledBack: Bool = false
    ) -> ProxyReconcileOutcome {
        // While a commit is in flight, generic reconciliation
        // could delete the marker of an edit whose commit then
        // fails and rolls back, leaving the new password paired
        // with the restored endpoint. Keep the marker (blocked)
        // until the commit settles; rolled-back reconciliation
        // from the completion itself is exempt.
        let transaction: ProxyTransaction
        switch Self.loadProxyTransaction(for: account.id) {
        case .none:
            // No marker: the pairing needs no proof, so an
            // unrelated in-flight commit must not seal the
            // password (the old order blocked first and
            // nothing ever unblocked it).
            return .noMarker
        case .unreadable:
            ProxyCredentialStore.markPasswordUnusable(for: account.id)
            if !rolledBack, !inFlightJobs.isEmpty {
                deferredProxyReconcileIDs.insert(account.id)
            }
            return .failed
        case .marker(let marker):
            transaction = marker
        }
        if !rolledBack, !inFlightJobs.isEmpty {
            ProxyCredentialStore.markPasswordUnusable(for: account.id)
            // Re-run once the pipeline settles (see
            // handlePersistResult) instead of leaving the
            // password blocked until the next launch/edit.
            deferredProxyReconcileIDs.insert(account.id)
            return .failed
        }
        // Dual-accept: checkpoints in a marker written by an
        // older build hold the legacy endpoint hash; matching
        // only the v2 hash would clear a correctly paired
        // password as ambiguous after an upgrade.
        let endpointHashes = Self.endpointHashes(
            account.proxySettings
        )
        // Fresh read, bypassing any earlier block: this is the
        // recovery path that decides whether the block lifts.
        let passwordState = ProxyCredentialStore.passwordState(
            for: account.id, useCache: false, ignoreBlock: true
        )
        guard let password = passwordState.passwordValue else {
            ProxyCredentialStore.markPasswordUnusable(for: account.id)
            return .failed
        }
        let checkpoints = transaction.resolvedCheckpoints

        func finish(_ outcome: ProxyReconcileOutcome)
            -> ProxyReconcileOutcome {
            Self.clearProxyTransaction(
                accountID: account.id, ifMarkerID: transaction.id
            )
            ProxyCredentialStore.markPasswordUsable(for: account.id)
            return outcome
        }
        func fail() -> ProxyReconcileOutcome {
            ProxyCredentialStore.markPasswordUnusable(for: account.id)
            return .failed
        }
        func restore(
            _ checkpoint: ProxyTransaction.Checkpoint
        ) -> ProxyReconcileOutcome {
            guard checkpoint.passwordKnown else { return fail() }
            if password == checkpoint.password {
                return finish(.reconciled)
            }
            return ProxyCredentialStore.setPassword(
                checkpoint.password, for: account.id
            ) ? finish(.reconciled) : fail()
        }

        if rolledBack {
            // The commit that carried this chain failed and the
            // account was restored to its durable endpoint. That
            // endpoint's earliest remaining checkpoint is the
            // durable pairing (finishProxyTransaction rebases
            // away checkpoints older than any durable edit).
            // This is the only safe reading of a password-only
            // chain, where endpoint+new-password otherwise looks
            // exactly like a landed target.
            guard let durable = checkpoints.first(where: {
                endpointHashes.contains($0.endpointHash)
            }) else {
                return ProxyCredentialStore.setPassword(
                    "", for: account.id
                ) ? finish(.clearedAmbiguous) : fail()
            }
            return restore(durable)
        }
        // Exact consistent checkpoint: pairing proven.
        if checkpoints.contains(where: {
            endpointHashes.contains($0.endpointHash)
                && $0.passwordKnown
                && $0.password == password
        }) {
            return finish(.reconciled)
        }
        // Endpoint is a known checkpoint but the password is
        // from another step of the chain: restore this
        // endpoint's password when it is unambiguous.
        let endpointCheckpoints = checkpoints.filter {
            endpointHashes.contains($0.endpointHash)
        }
        if !endpointCheckpoints.isEmpty {
            let knownPasswords = Set(
                endpointCheckpoints.filter(\.passwordKnown).map(\.password)
            )
            guard endpointCheckpoints.allSatisfy(\.passwordKnown),
                  knownPasswords.count == 1,
                  let only = endpointCheckpoints.first else {
                // Same endpoint, several passwords (password-only
                // chain) and the stored value matches none of
                // them: never guess, keep the marker and block.
                return fail()
            }
            return restore(only)
        }
        if !(transaction.oldPasswordKnown ?? true),
           password.isEmpty,
           checkpoints.contains(where: {
               endpointHashes.contains($0.endpointHash)
           }) {
            return finish(.clearedAmbiguous)
        }
        // Neither consistent state: never guess a pairing.
        return ProxyCredentialStore.setPassword("", for: account.id)
            ? finish(.clearedAmbiguous)
            : fail()
    }

    private func reconcileProxyTransactions() {
        // Startup runs this on the main actor. Enumerate the
        // marker service once instead of two Keychain reads
        // per account (marker + password) for every account:
        // on the happy path there are no markers and this is
        // a single enumeration. A failed enumeration falls
        // back to checking every account (fail-closed).
        let markerAccountIDs = KeychainHelper.accounts(
            service: Self.proxyTransactionService
        ).map { Set($0) }
        for account in accounts
        where markerAccountIDs?.contains(account.id.uuidString) ?? true {
            switch reconcileProxyTransaction(for: account) {
            case .clearedAmbiguous:
                proxyTransactionWarnings.append(account.shareableName)
            case .failed:
                proxyTransactionFailureWarnings.append(
                    account.shareableName
                )
            case .noMarker, .reconciled:
                break
            }
        }
    }

    /// Retry entry for the edit form's "retry reading" after
    /// a Keychain failure: re-run reconciliation now that the
    /// Keychain may be readable again, so a transient lock
    /// does not force a password re-entry. With no marker, a
    /// readable password lifts any stale block.
    func retryProxyPasswordReconciliation(for accountID: UUID) {
        guard let account = accounts.first(
            where: { $0.id == accountID }
        ) else { return }
        if reconcileProxyTransaction(for: account) == .noMarker {
            ProxyCredentialStore.liftBlockIfReadable(for: accountID)
        }
    }

    /// Moves legacy embedded passwords into the Keychain, only
    /// into empty slots (a stored password is newer and wins;
    /// the legacy copy is then simply dropped). Entries that
    /// fail stay pending and block commits (see commit()).
    private func migrateLegacyProxyPasswords(only onlyIDs: Set<UUID>? = nil) {
        guard !pendingLegacyProxyPasswords.isEmpty else { return }
        for (accountID, password) in pendingLegacyProxyPasswords
        where onlyIDs?.contains(accountID) ?? true {
            // A failed Keychain read is not an empty slot:
            // migrating over it would destroy the stored
            // (newer) password with the legacy copy. Keep the
            // entry pending -- commits stay blocked -- until
            // the slot is provably empty or provably occupied.
            switch ProxyCredentialStore.passwordState(
                for: accountID, useCache: false, ignoreBlock: true
            ) {
            case .noPassword:
                guard ProxyCredentialStore.setPassword(
                    password, for: accountID
                ) else { continue }
            case .password:
                // Stored password is newer and wins; the
                // legacy copy is simply dropped.
                break
            case .unavailable, .corrupt:
                continue
            }
            pendingLegacyProxyPasswords.removeValue(forKey: accountID)
        }
    }

    /// Every account ID whose credentials must survive a sweep:
    /// the published list, the durable snapshot a failed commit
    /// would roll back to, every in-flight commit candidate,
    /// accounts whose credentials detached import preparation
    /// is writing before publication, and legacy passwords
    /// still awaiting migration. An optimistically deleted
    /// account is absent from `accounts` but present in the
    /// durable snapshot until its delete commit lands, so it
    /// stays protected through the whole rollback window.
    private func protectedCredentialAccountIDs() -> Set<String> {
        var ids = Set(accounts.map { $0.id.uuidString })
        if let durableSnapshot {
            ids.formUnion(durableSnapshot.accounts.map { $0.id.uuidString })
        }
        for job in inFlightJobs.values {
            ids.formUnion(job.snapshot.accounts.map { $0.id.uuidString })
        }
        ids.formUnion(preparingCredentialAccountIDs.map(\.uuidString))
        ids.formUnion(pendingLegacyProxyPasswords.keys.map(\.uuidString))
        return ids
    }

    /// Deletes Keychain credentials (proxy password, transaction
    /// marker, pending cookies) whose account no longer exists:
    /// cleanup failures on delete/rollback otherwise orphaned
    /// them forever. Only runs on a complete, unfrozen load --
    /// with missing accounts unrecovered, their credentials are
    /// recovery data, not orphans. Enumeration runs detached.
    /// An item is deleted only if its account was unprotected
    /// both when the sweep started and when enumeration
    /// finished (grace across the enumeration window), and only
    /// the newest sweep may delete. Anything that became
    /// protected meanwhile -- or was protected at the start and
    /// deleted during enumeration -- waits for a later sweep,
    /// which delete/rollback cleanup failure already schedules.
    /// After the final main-actor check the detached deletion
    /// cannot race a resurrection: rollback targets the durable
    /// snapshot, future candidates derive from the published
    /// list, and in-preparation IDs are registered, all of
    /// which the protected set covers.
    private func scheduleOrphanCredentialSweep() {
        guard loadFailure == nil, !backupRotationFrozen else { return }
        orphanSweepGeneration += 1
        let sweepGeneration = orphanSweepGeneration
        let protectedAtStart = protectedCredentialAccountIDs()
        // Every per-account Keychain service, including
        // proxy-test outcomes (previously missing: a deleted
        // account's test outcome survived forever).
        let services = [
            KeychainHelper.pendingCookieService,
            KeychainHelper.proxyPasswordService,
            KeychainHelper.proxyTestOutcomeService,
            Self.proxyTransactionService
        ]
        Task.detached(priority: .utility) { [weak self] in
            var found: [(service: String, account: String)] = []
            for service in services {
                guard let names = KeychainHelper.accounts(
                    service: service
                ) else { continue }
                for name in names where UUID(uuidString: name) != nil {
                    found.append((service, name))
                }
            }
            guard !found.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self, self.loadFailure == nil,
                      !self.backupRotationFrozen,
                      sweepGeneration == self.orphanSweepGeneration
                else { return }
                let protected = protectedAtStart.union(
                    self.protectedCredentialAccountIDs()
                )
                let orphans = found.filter {
                    !protected.contains($0.account)
                }
                guard !orphans.isEmpty else { return }
                Task.detached(priority: .utility) {
                    for orphan in orphans {
                        KeychainHelper.delete(
                            account: orphan.account,
                            service: orphan.service
                        )
                    }
                }
            }
        }
    }

    // MARK: - Account mutations

    func selectAccount(id: UUID) {
        guard accounts.contains(where: { $0.id == id }), selectedAccountID != id else { return }
        // Lightweight persistence only: the account list is unchanged,
        // so a full accounts.json rewrite (serialize + .bak rotation +
        // fsync) per switch is wasted main-thread work. Startup
        // prefers this value over the file's possibly stale
        // `currentId`, and the next commit re-syncs both. Worst case
        // (defaults not yet flushed at a crash) the previous
        // selection is restored; no account data is at risk.
        selectedAccountID = id
        persistLightweightCurrentID(id)
    }

    @discardableResult
    func addAccount(draft: AccountDraft) -> Account? {
        guard nextSeq <= Self.maxSeq else {
            saveError = t("save_failed")
            return nil
        }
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
            tags: draft.parsedTags,
            proxySettings: draft.draftProxySettings,
            forceProxy: draft.forceProxy
        )
        if let imageData = draft.newAvatarImageData {
            account.avatarImageFileName = saveAvatarImage(
                data: imageData,
                accountID: account.id,
                extension: draft.newAvatarImageExtension
            )
            // A hand-picked image is custom even if saving the file
            // failed: automatic fetching must not second-guess it.
            account.avatarImageSource = .custom
            account.autoAvatarURLHash = nil
        }
        // Transaction marker first, then Keychain, then config
        // (same rule as updateAccount): a crash between the
        // password write and the durable config commit is
        // reconciled at load instead of leaving a mispairing.
        // Cleanup of the password/avatar happens in the commit
        // completion, i.e. only once the outcome is durable --
        // the optimistic publish alone proves nothing.
        let newPassword = draft.proxyEnabled ? draft.proxyPassword : ""
        guard let markerID = Self.beginProxyTransaction(
            accountID: account.id, oldSettings: nil, oldPassword: "",
            newSettings: account.proxySettings, newPassword: newPassword
        ) else {
            saveError = t("proxy_password_save_failed")
            if let fileName = account.avatarImageFileName {
                deleteAvatarImage(fileName: fileName)
            }
            return nil
        }
        guard ProxyCredentialStore.setPassword(
            newPassword, for: account.id
        ) else {
            // The account was never published. Remove the
            // marker only once the password slot is provably
            // empty; otherwise the marker is the only record
            // of the orphan value.
            if ProxyCredentialStore.clearPassword(for: account.id) {
                Self.clearProxyTransaction(accountID: account.id)
            }
            saveError = t("proxy_password_save_failed")
            if let fileName = account.avatarImageFileName {
                deleteAvatarImage(fileName: fileName)
            }
            return nil
        }
        var candidate = accounts
        candidate.append(account)
        let created = account
        let committed = commit(
            accounts: candidate, selectedID: account.id,
            nextSeq: nextSeq + 1,
            completion: { [weak self] success in
                if success {
                    Self.finishProxyTransaction(
                        accountID: created.id, markerID: markerID,
                        durableSettings: created.proxySettings,
                        durablePassword: newPassword
                    )
                } else {
                    // Rolled back: the created account is gone.
                    // Clear its password, and the marker only once
                    // that is proven; bump the proxy revision so
                    // any page built for it under the optimistic
                    // configuration is torn down.
                    if ProxyCredentialStore.clearPassword(
                        for: created.id
                    ) {
                        Self.clearProxyTransaction(accountID: created.id)
                    } else if let self {
                        self.saveError = self.t(
                            "proxy_password_save_failed"
                        )
                    }
                    self?.cancelProxyBoundWork(for: created.id)
                    self?.proxyRevision += 1
                    if let fileName = created.avatarImageFileName {
                        self?.deleteAvatarImage(fileName: fileName)
                    }
                }
            }
        )
        guard committed else {
            // Validation refused before publishing; the
            // completion already ran the cleanup above.
            return nil
        }
        cancelProxyBoundWork(for: account.id)
        proxyRevision += 1
        return account
    }

    @discardableResult
    func updateAccount(draft: AccountDraft) -> Bool {
        guard let id = draft.id,
              let index = accounts.firstIndex(where: { $0.id == id }) else {
            return false
        }
        // A legacy password still awaiting Keychain migration is
        // the only copy; editing the proxy first would pair /
        // overwrite it. Migrate now or refuse the edit.
        if pendingLegacyProxyPasswords[id] != nil {
            migrateLegacyProxyPasswords(only: [id])
            if pendingLegacyProxyPasswords[id] != nil {
                saveError = t("proxy_password_save_failed")
                return false
            }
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
        let oldProxySettings = account.proxySettings
        let oldForceProxy = account.forceProxy
        // Fresh read with failure kept distinct from empty:
        // treating an unreadable password as "" would write
        // that "" into the transaction marker as the rollback
        // target, and a rolled-back commit would then
        // "restore" it over the real password.
        let oldPasswordState = ProxyCredentialStore.passwordState(
            for: id, useCache: false
        )
        account.proxySettings = draft.draftProxySettings
        account.forceProxy = draft.forceProxy

        var newFileName: String?
        if let imageData = draft.newAvatarImageData {
            newFileName = saveAvatarImage(
                data: imageData,
                accountID: id,
                extension: draft.newAvatarImageExtension
            )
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

        // Endpoint identity changed -- scheme, host, port or
        // username (ProxySettings equality covers all four) --
        // but the password was merely carried over from the
        // old endpoint (not re-entered/confirmed in this
        // edit): clear it instead of pairing -- and sending --
        // the old endpoint's password to the new one. A scheme
        // downgrade, a different port on the same host, or a
        // different username is a different credential
        // recipient just as much as a different host. The edit
        // form sets proxyPasswordExplicitlySet when the user
        // actually types/confirms the password, which is the
        // only way reuse across endpoints is honoured.
        var newPassword = draft.proxyEnabled ? draft.proxyPassword : ""
        let endpointChanged = oldProxySettings != account.proxySettings
        let proxyRelevant = endpointChanged || draft.proxyEnabled
            || oldProxySettings != nil
        let oldProxyPassword: String
        let oldPasswordKnown: Bool
        if let known = oldPasswordState.passwordValue {
            oldProxyPassword = known
            oldPasswordKnown = true
        } else if !proxyRelevant {
            // No proxy before or after: leave any stale stored
            // password untouched rather than clearing a value
            // that could not be read.
            oldProxyPassword = ""
            oldPasswordKnown = false
        } else if draft.proxyPasswordExplicitlySet {
            // Explicit re-entry is the recovery path for an
            // unreadable/blocked password. The marker records
            // the rollback password as unknown, so a failed
            // commit blocks the account instead of restoring
            // an invented empty password.
            oldProxyPassword = ""
            oldPasswordKnown = false
        } else {
            saveError = t("proxy_password_unavailable")
            if let newFileName {
                deleteAvatarImage(fileName: newFileName)
            }
            return false
        }
        var clearedCarriedPassword = false
        if endpointChanged, account.proxySettings != nil,
           !draft.proxyPasswordExplicitlySet,
           oldPasswordKnown, !oldProxyPassword.isEmpty,
           newPassword == oldProxyPassword {
            newPassword = ""
            clearedCarriedPassword = true
        }
        // Transaction marker first, then Keychain, then config:
        // persisting the new endpoint while the Keychain still
        // holds the old password (or the reverse after a kill
        // in between) would pair and send the wrong credential.
        // The marker makes every crash point reconcilable at
        // load; if the password cannot be written, nothing is
        // persisted and reconciliation decides the old pair.
        let passwordChanged = proxyRelevant
            && (!oldPasswordKnown || oldProxyPassword != newPassword)
        var markerID: UUID?
        if passwordChanged || endpointChanged {
            guard let writtenMarkerID = Self.beginProxyTransaction(
                accountID: id, oldSettings: oldProxySettings,
                oldPassword: oldProxyPassword,
                oldPasswordKnown: oldPasswordKnown,
                newSettings: account.proxySettings,
                newPassword: newPassword,
                allowReplacingUnchainedMarker:
                    draft.proxyPasswordExplicitlySet
            ) else {
                saveError = t("proxy_password_save_failed")
                if let newFileName {
                    deleteAvatarImage(fileName: newFileName)
                }
                return false
            }
            markerID = writtenMarkerID
        }
        if passwordChanged,
           !ProxyCredentialStore.setPassword(newPassword, for: id) {
            // Never delete the marker here: it may be chained
            // onto an earlier unfinished transaction whose
            // rollback record this would destroy, and the
            // failed write may or may not have landed.
            // Reconcile against the still-published old
            // account instead; failure keeps the marker and
            // blocks the password, and the revision bump
            // tears down any page that would use it.
            let current = accounts[index]
            switch reconcileProxyTransaction(for: current) {
            case .clearedAmbiguous:
                saveError = t("proxy_password_cleared_names")
                    + current.shareableName
                cancelProxyBoundWork(for: id)
                proxyRevision += 1
            case .failed:
                saveError = t("proxy_password_unavailable")
                cancelProxyBoundWork(for: id)
                proxyRevision += 1
            case .noMarker, .reconciled:
                saveError = t("proxy_password_save_failed")
            }
            if let newFileName {
                deleteAvatarImage(fileName: newFileName)
            }
            return false
        }
        let savedAccount = account
        let replacedFileName = draft.existingAvatarImageFileName
        let committed = commit(
            accounts: candidate, selectedID: selectedAccountID,
            nextSeq: nextSeq,
            completion: { [weak self] success in
                guard let self else { return }
                if success {
                    if let markerID {
                        Self.finishProxyTransaction(
                            accountID: id, markerID: markerID,
                            durableSettings: savedAccount.proxySettings,
                            durablePassword: newPassword
                        )
                    }
                    // Clean up the replaced/removed image only
                    // after the save is durable.
                    if let replacedFileName,
                       replacedFileName != savedAccount.avatarImageFileName {
                        self.deleteAvatarImage(fileName: replacedFileName)
                    }
                    if clearedCarriedPassword {
                        self.saveError = self.t(
                            "proxy_password_cleared_host_change"
                        )
                    }
                } else {
                    // State already rolled back to durable; reconcile
                    // the Keychain pair against it (restores the old
                    // password, clears + warns if ambiguous, or
                    // keeps the marker and blocks the password if
                    // the pairing cannot be proven). Then bump the
                    // proxy revision unconditionally: the optimistic
                    // edit rebuilt live pages under the new endpoint
                    // and/or new password, and rollbackToDurable
                    // only sees endpoint changes -- a password-only
                    // rollback would otherwise leave pages running
                    // with the rolled-back password. The bump runs
                    // after reconciliation in the same turn, so the
                    // rebuild reads the restored (or blocked) state.
                    if let current = self.accounts.first(
                        where: { $0.id == id }
                    ) {
                        switch self.reconcileProxyTransaction(
                            for: current, rolledBack: true
                        ) {
                        case .clearedAmbiguous:
                            self.saveError = self.t(
                                "proxy_password_cleared_names"
                            ) + current.shareableName
                        case .failed:
                            self.saveError = self.t(
                                "proxy_password_unavailable"
                            )
                        case .noMarker, .reconciled:
                            break
                        }
                    }
                    self.cancelProxyBoundWork(for: id)
                    self.proxyRevision += 1
                    if let newFileName {
                        self.deleteAvatarImage(fileName: newFileName)
                    }
                }
            }
        )
        guard committed else {
            return false
        }
        if oldProxySettings != account.proxySettings || passwordChanged
            || oldForceProxy != account.forceProxy {
            cancelProxyBoundWork(for: id)
            proxyRevision += 1
        }
        return true
    }

    func deleteAccount(id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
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
        // In-flight native work for this account snapshotted
        // its proxy pairing; the account is leaving (or, on
        // rollback, being restored), so abort it now rather
        // than at the durable outcome.
        cancelProxyBoundWork(for: id)
        // The account disappears from the UI immediately
        // (optimistic publish), but credential/avatar/web-data
        // destruction waits for the durable outcome: destroying
        // them for a delete that then fails and rolls back
        // would resurrect an account stripped of its login.
        commit(
            accounts: candidate,
            selectedID: newSelection,
            nextSeq: nextSeq,
            groups: candidateGroups,
            threads: candidateThreads
        ) { [weak self] success in
            guard let self else { return }
            // Either outcome changes which pages may run: a
            // durable delete must tear down the deleted
            // account's live page instead of leaving it loading
            // under its old proxy, and a rolled-back delete
            // resurrects the account, whose page must
            // revalidate against the restored configuration.
            self.cancelProxyBoundWork(for: id)
            self.proxyRevision += 1
            guard success else { return }
            self.loginStates.removeValue(forKey: id)
            // Surface credential-cleanup failures instead of
            // silently leaving session cookies / the proxy
            // password in the Keychain for a deleted account.
            // The marker (which holds password copies) is
            // deleted only once the password itself is proven
            // gone; if that fails, both stay and are reported.
            let pendingCleared = CredentialService.clearPendingCookies(for: id)
            let passwordCleared = ProxyCredentialStore.setPassword("", for: id)
            let markerCleared = passwordCleared
                && Self.clearProxyTransaction(accountID: id)
            let testOutcomeCleared = KeychainHelper.delete(
                account: id.uuidString,
                service: KeychainHelper.proxyTestOutcomeService
            )
            if !pendingCleared || !passwordCleared || !markerCleared
                || !testOutcomeCleared {
                self.saveError = self.t("save_failed")
                self.scheduleOrphanCredentialSweep()
            }
            if let fileName = removed.avatarImageFileName {
                self.deleteAvatarImage(fileName: fileName)
            }
            // Delete the persistent data store through the
            // durable queue: the ID is persisted before the
            // first attempt, so a kill/backgrounding mid-retry
            // (or WebKit holding the store past every retry)
            // retries on the next launch instead of leaving
            // the deleted account's login data behind forever.
            CookieService.enqueueWebsiteDataDeletion(id) { [weak self] in
                guard let self, self.saveError == nil else { return }
                let isChinese = (self.languageMode == .system
                    ? Self.systemLanguage : self.languageMode) == .zh
                self.saveError = isChinese
                    ? "账号已删除，但其网页数据清理暂时失败，已记录并将在下次启动时重试，残留数据可能仍在设备上。"
                    : "The account was deleted, but its web data could not be removed yet; this has been recorded and will retry on the next launch, and residual data may remain on this device."
            }
        }
    }

    func moveAccounts(fromOffsets: IndexSet, toOffset: Int) {
        var candidate = accounts
        candidate.move(fromOffsets: fromOffsets, toOffset: toOffset)
        commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    /// Outcome of an import, reported by the caller in its
    /// single result alert. Failures are explicit here instead
    /// of a separate store.saveError alert racing the result
    /// (the old flow could show "imported: 0" as success while
    /// the real error alert was dropped, and the invalid-proxy
    /// warning was swallowed the same way).
    private struct ImportPreparedAccount {
        var account: Account
        var needsDefaultName: Bool
        var invalidProxy: Bool
        var droppedAvatar: Bool
        var writtenFile: String?
        var markerID: UUID
    }

    struct ImportResult {
        var created: [Account] = []
        /// Accounts whose proxy was invalid (or forced without
        /// one): retained fail-closed, named for the user.
        var invalidProxyNames: [String] = []
        /// Accounts whose avatar image was dropped (oversized,
        /// unsupported type, or write failure).
        var droppedAvatarNames: [String] = []
        /// Exact duplicates within the import batch that were
        /// skipped (same name/proxy/cookies), named for the
        /// user instead of silently creating copies.
        var skippedDuplicateNames: [String] = []
        /// Index into the caller's imported array for each
        /// created account (dedupe may have removed entries,
        /// so created/imported no longer zip 1:1).
        var createdSourceIndices: [Int] = []
        /// User-facing failure message; created is empty then.
        var errorMessage: String?
    }

    /// Appends imported accounts with fresh IDs; never overwrites
    /// existing accounts and keeps the current selection (unless
    /// the list was empty). Avatar hashing/writing and Keychain
    /// writes run detached; the main actor assigns sequence
    /// numbers, publishes, and awaits the durable commit before
    /// reporting success. All-or-nothing.
    func importAccounts(
        _ importedInput: [CredentialService.ImportedAccount]
    ) async -> ImportResult {
        // Dedupe exact duplicates within the batch (same
        // name, proxy, force flag and cookie set): importing
        // a file that lists one account twice must not create
        // two copies. Accounts differing in any of those --
        // including a deliberate second copy with its own
        // login -- are kept. Skipped names are reported.
        var seenImportKeys: Set<String> = []
        var skippedDuplicateNames: [String] = []
        var createdSourceIndices: [Int] = []
        let imported = importedInput.enumerated().filter { pair in
            let item = pair.element
            let archive = item.archive
            var material = archive.name + "\u{1}" + archive.proxy
                + "\u{1}" + String(archive.forceProxy)
            for cookie in archive.cookies {
                material += "\u{1}" + cookie.domain + "\u{2}"
                    + cookie.path + "\u{2}" + cookie.name
                    + "\u{2}" + cookie.value
            }
            let key = SHA256.hash(data: Data(material.utf8))
                .map { String(format: "%02x", $0) }.joined()
            guard seenImportKeys.insert(key).inserted else {
                skippedDuplicateNames.append(archive.name)
                return false
            }
            createdSourceIndices.append(pair.offset)
            return true
        }.map(\.element)
        guard !imported.isEmpty else {
            return ImportResult(errorMessage: t("import_empty"))
        }
        guard imported.count <= 200 else {
            return ImportResult(errorMessage: t("credential_too_large"))
        }
        // Pre-check the account cap before writing any avatar or
        // Keychain entry.
        guard accounts.count + imported.count
                <= Self.maxStoredAccounts else {
            return ImportResult(
                errorMessage: accountLimitMessage(importing: imported.count)
            )
        }
        guard loadFailure == nil else {
            return ImportResult(errorMessage: t("load_failed_message"))
        }
        guard nextSeq + Int64(imported.count) - 1 <= Self.maxSeq else {
            return ImportResult(errorMessage: t("save_failed"))
        }
        let baseCount = accounts.count
        let avatarsDirectory = avatarsDirectory
        // IDs are minted and registered here, before detached
        // preparation writes any marker/password: the orphan
        // sweep must never delete credentials of an account
        // that exists only in preparation so far. Registration
        // lasts until this import's durable outcome is known
        // (the defer runs after the commit resolves); by then
        // the accounts are in the published/durable lists, or
        // preparation cleanup has removed their credentials.
        let preparedIDs = imported.map { _ in UUID() }
        preparingCredentialAccountIDs.formUnion(preparedIDs)
        defer {
            preparingCredentialAccountIDs.subtract(preparedIDs)
        }
        // Detached preparation: parse proxies, hash + write
        // avatar files (up to 200 x 5MB -- SHA256 and file IO
        // must not run on the main actor), write transaction
        // markers + Keychain passwords. Sequence numbers and
        // default names are assigned back on the main actor so
        // a concurrent add cannot collide.
        let preparation: (
            prepared: [ImportPreparedAccount], keychainFailed: Bool
        ) = await Task.detached(priority: .userInitiated) {
                var prepared: [ImportPreparedAccount] = []
                var writtenPasswordIDs: [UUID] = []
                var writtenFiles: [String] = []
                for (offset, item) in imported.enumerated() {
                    let archive = item.archive
                    let parsedProxy = ProxySettings.parse(archive.proxy)
                    var invalidProxy = false
                    var settings: ProxySettings?
                    var password = ""
                    if archive.proxy.isEmpty {
                        // Forced proxy with none configured:
                        // retained as-is, fail-closed, warned.
                        invalidProxy = archive.forceProxy
                    } else if let parsedProxy, let parsed = parsedProxy.settings {
                        settings = parsed
                        password = parsedProxy.password
                    } else {
                        // Invalid proxy: retain the fail-closed
                        // placeholder (even when forceProxy is
                        // off) instead of silently going direct.
                        settings = Account.invalidProxyPlaceholder
                        invalidProxy = true
                    }
                    // Archive names/tags may be far larger than
                    // the local caps; clip to local limits. An
                    // empty archive name gets a default on the
                    // main actor instead of failing the import.
                    let trimmedName = archive.name
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    var account = Account(
                        id: preparedIDs[offset],
                        seq: 0,
                        name: String(trimmedName.prefix(16)),
                        nameIsCustom: !Account.isDefaultName(
                            String(trimmedName.prefix(16))
                        ),
                        avatarText: String(archive.avatar.prefix(2)),
                        colorHex: AccountPalette.colors[
                            (baseCount + offset)
                                % AccountPalette.colors.count
                        ],
                        tags: Array(archive.tags.prefix(20).map {
                            String($0.prefix(32))
                        }),
                        proxySettings: settings,
                        forceProxy: archive.forceProxy
                    )
                    var droppedAvatar = false
                    var writtenFile: String?
                    if let imageData = item.avatarImageData {
                        let ext = archive.avatarExtension
                            .trimmingCharacters(
                                in: CharacterSet(charactersIn: ".")
                            )
                            .lowercased()
                        if imageData.count <= 5 * 1024 * 1024,
                           ["png", "jpg", "jpeg", "bmp", "gif"]
                               .contains(ext),
                           Self.hasKnownImageMagic(imageData),
                           let fileName = Self.saveAvatarImage(
                               data: imageData,
                               accountID: account.id,
                               extension: ext,
                               directory: avatarsDirectory
                           ) {
                            account.avatarImageFileName = fileName
                            // Imported images are user-chosen on
                            // the source device; automatic
                            // fetching must not replace them.
                            account.avatarImageSource = .custom
                            writtenFile = fileName
                            writtenFiles.append(fileName)
                        } else {
                            droppedAvatar = true
                        }
                    }
                    // Marker + password before the config commit
                    // (crash-reconcilable, see updateAccount).
                    // Cleanup deletes a marker only once its
                    // password is provably gone; a failed clear
                    // keeps both and is reported, never silently
                    // orphaned without a record.
                    guard let markerID = Self.beginProxyTransaction(
                        accountID: account.id, oldSettings: nil,
                        oldPassword: "", newSettings: settings,
                        newPassword: password
                    ) else {
                        Self.cleanupImportPreparation(
                            passwordIDs: writtenPasswordIDs,
                            files: writtenFiles,
                            avatarsDirectory: avatarsDirectory
                        )
                        return (prepared: [], keychainFailed: true)
                    }
                    guard ProxyCredentialStore.setPassword(
                        password, for: account.id
                    ) else {
                        if ProxyCredentialStore.clearPassword(
                            for: account.id
                        ) {
                            Self.clearProxyTransaction(
                                accountID: account.id
                            )
                        }
                        Self.cleanupImportPreparation(
                            passwordIDs: writtenPasswordIDs,
                            files: writtenFiles,
                            avatarsDirectory: avatarsDirectory
                        )
                        return (prepared: [], keychainFailed: true)
                    }
                    writtenPasswordIDs.append(account.id)
                    // Pending session cookies before the
                    // account commit too: a kill after the
                    // commit but before the caller's cookie
                    // injection then still replays the login
                    // on first open, and a pending-save
                    // failure aborts the whole import here
                    // instead of stranding a logged-out
                    // account. No captured cookies means no
                    // pending copy may exist for this fresh ID.
                    let pendingSaved = archive.cookiesCaptured
                        ? CredentialService
                            .savePendingCookiesForImport(
                                archive.cookies, for: account.id
                            )
                        : CredentialService
                            .discardPendingCookiesForImport(
                                for: account.id
                            )
                    guard pendingSaved else {
                        Self.cleanupImportPreparation(
                            passwordIDs: writtenPasswordIDs,
                            files: writtenFiles,
                            avatarsDirectory: avatarsDirectory
                        )
                        return (prepared: [], keychainFailed: true)
                    }
                    prepared.append(ImportPreparedAccount(
                        account: account,
                        needsDefaultName: trimmedName.isEmpty,
                        invalidProxy: invalidProxy,
                        droppedAvatar: droppedAvatar,
                        writtenFile: writtenFile,
                        markerID: markerID
                    ))
                }
                return (prepared: prepared, keychainFailed: false)
            }.value

        guard !preparation.keychainFailed else {
            // Preparation cleanup may itself have failed to
            // clear a password/marker/pending copy; sweep for
            // the orphans once this import's IDs are
            // unregistered (defer above).
            scheduleOrphanSweepAfterImportCleanup()
            return ImportResult(
                errorMessage: t("proxy_password_save_failed")
            )
        }
        // Re-check the cap: accounts may have been added while
        // preparation ran detached.
        guard accounts.count + preparation.prepared.count
                <= Self.maxStoredAccounts else {
            let cleaned = await Self.rollbackImportPreparation(
                preparation.prepared.map {
                    (id: $0.account.id, file: $0.writtenFile)
                },
                avatarsDirectory: avatarsDirectory
            )
            if !cleaned { scheduleOrphanSweepAfterImportCleanup() }
            return ImportResult(
                errorMessage: cleaned
                    ? accountLimitMessage(
                        importing: preparation.prepared.count
                    )
                    : accountLimitMessage(
                        importing: preparation.prepared.count
                    ) + "\n" + t("proxy_password_save_failed")
            )
        }
        var candidate = accounts
        var created: [Account] = []
        var seq = nextSeq
        for item in preparation.prepared {
            var account = item.account
            account.seq = seq
            if item.needsDefaultName {
                account.name = defaultAccountName(index: Int(seq))
                account.nameIsCustom = false
            }
            seq += 1
            candidate.append(account)
            created.append(account)
        }
        let selection = selectedAccountID ?? created.first?.id
        // Completion callback, no commitAsync continuation
        // wrapper: success must be proven durable before
        // reporting imported counts, but importAccounts keeps
        // its async signature for its caller, so poll the
        // completion's result (invoked exactly once on the
        // main actor) instead of bridging with a continuation.
        // Cancellation does not abandon the wait -- the old
        // continuation also resumed only with the durable
        // outcome -- so a cancelled task yields instead of
        // sleeping (sleep would throw immediately and spin).
        var durableResult: Bool?
        commit(
            accounts: candidate, selectedID: selection, nextSeq: seq,
            suppressSaveError: true
        ) { success in
            durableResult = success
        }
        while durableResult == nil {
            if Task.isCancelled {
                await Task.yield()
            } else {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        let durable = durableResult ?? false
        guard durable else {
            let cleaned = await Self.rollbackImportPreparation(
                preparation.prepared.map {
                    (id: $0.account.id, file: $0.writtenFile)
                },
                avatarsDirectory: avatarsDirectory
            )
            // The optimistic publish may already have built
            // pages for the imported accounts; rollback alone
            // does not tear them down. Native work started
            // for them during the commit window likewise
            // snapshotted a pairing that no longer exists.
            cancelProxyBoundWork(
                for: preparation.prepared.map(\.account.id)
            )
            proxyRevision += 1
            if !cleaned { scheduleOrphanSweepAfterImportCleanup() }
            return ImportResult(
                errorMessage: cleaned
                    ? t("import_failed")
                    : t("import_failed") + "\n"
                        + t("proxy_password_save_failed")
            )
        }
        for item in preparation.prepared {
            Self.finishProxyTransaction(
                accountID: item.account.id, markerID: item.markerID
            )
        }
        cancelProxyBoundWork(for: created.map(\.id))
        proxyRevision += 1
        return ImportResult(
            created: created,
            invalidProxyNames: zip(created, preparation.prepared)
                .filter { $0.1.invalidProxy }
                .map { $0.0.shareableName },
            droppedAvatarNames: zip(created, preparation.prepared)
                .filter { $0.1.droppedAvatar }
                .map { $0.0.shareableName },
            skippedDuplicateNames: skippedDuplicateNames,
            createdSourceIndices: createdSourceIndices,
            errorMessage: nil
        )
    }

    /// Orphan sweep deferred past importAccounts' defer that
    /// unregisters the preparing IDs: scheduling immediately
    /// would capture those IDs as protected and the sweep
    /// would spare exactly the orphans it was meant to reap.
    private func scheduleOrphanSweepAfterImportCleanup() {
        // GCD, not Task/yield: the main-queue block runs after
        // importAccounts returns (and its defer unregisters
        // the preparing IDs), same ordering the yield gave.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduleOrphanCredentialSweep()
            }
        }
    }

    /// Synchronous variant for the detached preparation
    /// loop: same marker-after-password rule as below.
    nonisolated private static func cleanupImportPreparation(
        passwordIDs: [UUID], files: [String],
        avatarsDirectory: URL
    ) {
        for accountID in passwordIDs
        where ProxyCredentialStore.clearPassword(for: accountID) {
            clearProxyTransaction(accountID: accountID)
        }
        for accountID in passwordIDs {
            CredentialService.discardPendingCookiesForImport(
                for: accountID
            )
        }
        for file in files {
            try? FileManager.default.removeItem(
                at: avatarsDirectory.appendingPathComponent(file)
            )
        }
    }

    /// Returns whether every prepared password (and its
    /// marker) is provably gone. A marker is deleted only
    /// after its password clear succeeds; otherwise both
    /// stay as the record of the orphan value.
    @discardableResult
    private static func rollbackImportPreparation(
        _ items: [(id: UUID, file: String?)],
        avatarsDirectory: URL
    ) async -> Bool {
        await Task.detached(priority: .utility) {
            var allCleaned = true
            for item in items {
                if ProxyCredentialStore.clearPassword(for: item.id) {
                    if !clearProxyTransaction(accountID: item.id) {
                        allCleaned = false
                    }
                } else {
                    allCleaned = false
                }
                if !CredentialService
                    .discardPendingCookiesForImport(for: item.id) {
                    allCleaned = false
                }
                if let file = item.file {
                    try? FileManager.default.removeItem(
                        at: avatarsDirectory.appendingPathComponent(file)
                    )
                }
            }
            return allCleaned
        }.value
    }

    /// Cheap magic-byte gate so a non-image payload is dropped
    /// (and reported) at import instead of becoming a broken
    /// avatar file. Full decode still happens at display time.
    nonisolated private static func hasKnownImageMagic(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(12))
        guard head.count >= 3 else { return false }
        if head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF {
            return true // JPEG
        }
        if head.count >= 8,
           Array(head.prefix(8))
               == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            return true // PNG
        }
        if head.count >= 6,
           Array(head.prefix(6)) == Array("GIF87a".utf8)
               || Array(head.prefix(6)) == Array("GIF89a".utf8) {
            return true
        }
        if head.count >= 2, head[0] == 0x42, head[1] == 0x4D {
            return true // BMP "BM"
        }
        return false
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
        mergedThreads
            .filter { $0.groupID == groupID }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    /// Stored invalid reason wins; signed-out is derived live so it
    /// clears itself after the user signs in again.
    func effectiveInvalidReason(for record: MergedThreadRecord) -> ThreadInvalidReason? {
        if let stored = record.invalidReason {
            return stored
        }
        guard accounts.contains(where: { $0.id == record.accountID }) else {
            return .accountDeleted
        }
        guard let group = workGroups.first(where: { $0.id == record.groupID }),
              group.memberIDs.contains(record.accountID) else {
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
    private var pendingThreadScanCommit: DispatchWorkItem?
    private static let threadScanCommitDelay: TimeInterval = 5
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
        guard workGroups.contains(where: { $0.id == groupID }) else { return }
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
            if let index = candidate.firstIndex(where: { $0.id == recordID }) {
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
        // DispatchWorkItem debounce: cancelling the previous
        // item before it fires prevents it running at all, so
        // a superseded flush can neither commit nor clear the
        // newer item's slot (the old Task needed an explicit
        // isCancelled check for the same guarantee).
        pendingThreadScanCommit?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingThreadScanCommit = nil
                // Scan records are a rediscoverable cache: a
                // failed flush rolls back silently instead of
                // popping a save-error alert for background work.
                self.commit(
                    accounts: self.accounts,
                    selectedID: self.selectedAccountID,
                    nextSeq: self.nextSeq,
                    threads: self.mergedThreads,
                    suppressSaveError: true
                )
            }
        }
        pendingThreadScanCommit = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.threadScanCommitDelay,
            execute: item
        )
    }

    func removeThread(id: String) {
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            threads: mergedThreads.filter { $0.id != id }
        )
    }

    func clearThreadInvalid(id: String) {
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
    func setThemeMode(_ mode: ThemeMode) {
        guard themeMode != mode else { return }
        let old = themeMode
        themeMode = mode
        if !persist() { themeMode = old }
    }

    func setLanguageMode(_ mode: LanguageMode) {
        guard languageMode != mode else { return }
        let old = languageMode
        languageMode = mode
        if !persist() { languageMode = old }
    }

    func setAutoApproveLevel(_ level: Int) {
        let clamped = min(1, max(0, level))
        guard autoApproveLevel != clamped else { return }
        let old = autoApproveLevel
        autoApproveLevel = clamped
        if !persist() { autoApproveLevel = old }
    }

    func setLiquidGlassEnabled(_ enabled: Bool) {
        guard liquidGlassEnabled != enabled else { return }
        let old = liquidGlassEnabled
        liquidGlassEnabled = enabled
        if !persist() { liquidGlassEnabled = old }
    }

    func setTaskBoardEnabled(_ enabled: Bool) {
        guard taskBoardEnabled != enabled else { return }
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            taskBoard: enabled
        )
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
        if !persist() {
            // Refused (e.g. legacy migration pending): do not keep
            // a timestamp that was never persisted as if checked.
            lastUpdateCheckAt = 0
        }
    }

    var updateCheckDue: Bool {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // A future/corrupt stored timestamp must not suppress
        // checks for years.
        guard lastUpdateCheckAt >= 0, lastUpdateCheckAt <= now else {
            return true
        }
        return now - lastUpdateCheckAt >= 24 * 60 * 60 * 1000
    }

    // MARK: - Login state

    /// Single sequential worker behind both refresh entry
    /// points (batch sweep and per-page didFinish): the two
    /// used to run in parallel and re-read the same account's
    /// cookie store concurrently. Requests now queue here and
    /// dedupe -- an ID already queued (or queued in the
    /// current batch, not yet read) is read once, after the
    /// request, so it is fresh enough; an ID whose read is
    /// already in flight may predate the cookie change that
    /// prompted the request (didFinish right after sign-in),
    /// so it gets exactly one re-read and the in-flight
    /// result is dropped instead of flashing a stale state.
    private var loginStatePendingIDs: [UUID] = []
    private var loginStateQueuedBatchIDs: Set<UUID> = []
    private var loginStateInFlightID: UUID?
    private var loginStateRerunIDs: Set<UUID> = []
    private var loginStateWorkerRunning = false
    /// Per-read cap for login dots only (was the 15s
    /// allCookies default, so a wedged store stalled the
    /// whole sweep N x 15s). Export/restore keep 15s.
    private static let loginStateReadTimeout: TimeInterval = 5
    /// Publish once per batch of two: one publish for the
    /// whole sweep delayed every dot behind the slowest
    /// account, one per account re-rendered the whole tree
    /// (including any open sheet) per cookie-store read.
    private static let loginStateBatchSize = 2

    func refreshLoginStates() {
        enqueueLoginStateRefresh(ids: accounts.map(\.id))
    }

    func refreshLoginState(id: UUID) {
        enqueueLoginStateRefresh(ids: [id])
    }

    private func enqueueLoginStateRefresh(ids: [UUID]) {
        for id in ids {
            if id == loginStateInFlightID {
                loginStateRerunIDs.insert(id)
            } else if !loginStateQueuedBatchIDs.contains(id),
                      !loginStatePendingIDs.contains(id) {
                loginStatePendingIDs.append(id)
            }
        }
        guard !loginStateWorkerRunning,
              !loginStatePendingIDs.isEmpty else { return }
        loginStateWorkerRunning = true
        // GCD, no Swift Task: the batch sweep is scheduled
        // on the cold-launch chain (build 22 crash class).
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.runLoginStateWorkerStep()
            }
        }
    }

    private func runLoginStateWorkerStep() {
        // Sequential reads, no withTaskGroup/Task: each
        // read is a GCD-timed callback, so the main thread
        // is never blocked; only total sweep time grows
        // with account count (capped per account, published
        // batch by batch). Requests enqueued while a read
        // is in flight are picked up by the next step; the
        // empty check and clearing the running flag are
        // one synchronous segment, so no request can slip
        // between them and strand in the queue.
        guard !loginStatePendingIDs.isEmpty else {
            loginStateWorkerRunning = false
            return
        }
        let batch = Array(
            loginStatePendingIDs.prefix(Self.loginStateBatchSize)
        )
        loginStatePendingIDs.removeFirst(batch.count)
        loginStateQueuedBatchIDs = Set(batch)
        processLoginStateBatch(batch, index: 0, results: [:])
    }

    private func processLoginStateBatch(
        _ batch: [UUID], index: Int,
        results: [UUID: LoginState]
    ) {
        guard index < batch.count else {
            var next = loginStates
            for (id, state) in results where next[id] != state {
                next[id] = state
            }
            if next != loginStates { loginStates = next }
            runLoginStateWorkerStep()
            return
        }
        let id = batch[index]
        loginStateQueuedBatchIDs.remove(id)
        loginStateInFlightID = id
        CookieService.loginState(
            for: id, timeout: Self.loginStateReadTimeout
        ) { [weak self] state in
            guard let self else { return }
            self.loginStateInFlightID = nil
            var results = results
            if self.loginStateRerunIDs.remove(id) != nil {
                if !self.loginStatePendingIDs.contains(id) {
                    self.loginStatePendingIDs.append(id)
                }
            } else {
                results[id] = state
            }
            self.processLoginStateBatch(
                batch, index: index + 1, results: results
            )
        }
    }

    /// Stores a freshly detected sign-in identity (email/phone).
    /// Persists through the normal commit path (backup rotation
    /// included) and only when the value actually changed, so probe
    /// results never churn the file. A user-chosen name is untouched;
    /// identity only drives the display of automatic accounts.
    func applyDetectedIdentity(id: UUID, identity: String) {
        let cleaned = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 128,
              let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].identity != cleaned else {
            return
        }
        var candidate = accounts
        candidate[index].identity = cleaned
        commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    // MARK: - Avatar images

    /// Stores a freshly fetched automatic (Muse assistant) avatar.
    /// Re-checks the source at apply time so a custom avatar chosen
    /// while the fetch was in flight always wins; unchanged
    /// content (the stored file name embeds its SHA256) with the
    /// image already on disk is a no-op, while new bytes behind
    /// an unchanged URL still refresh. Persists
    /// through the normal commit path and deletes the replaced
    /// file only after a successful save.
    func applyAutoAvatar(
        id: UUID, imageData: Data, imageExtension: String, sourceURLHash: String
    ) {
        guard imageData.count <= 5 * 1024 * 1024,
              let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].avatarImageSource == .auto else {
            return
        }
        // No URL-hash early return: the same URL can serve new
        // bytes, and only the content hash in the file name
        // proves nothing changed (checked after the detached
        // hash below).
        // Decode validation + SHA256 + file write detached
        // (up to 5MB); the main actor re-checks provenance
        // before committing, so a custom avatar chosen while
        // this was in flight still wins.
        let directory = avatarsDirectory
        Task.detached(priority: .utility) {
            guard UIImage(data: imageData) != nil,
                  let fileName = Self.saveAvatarImage(
                      data: imageData, accountID: id,
                      extension: imageExtension, directory: directory
                  ) else { return }
            await MainActor.run {
                guard let index = self.accounts.firstIndex(
                          where: { $0.id == id }
                      ),
                      self.accounts[index].avatarImageSource == .auto
                else {
                    // Content-addressed name: if the account's
                    // current (custom) avatar is this very file,
                    // it is not ours to remove.
                    if self.accounts.first(where: { $0.id == id })?
                        .avatarImageFileName != fileName {
                        try? FileManager.default.removeItem(
                            at: directory.appendingPathComponent(fileName)
                        )
                    }
                    return
                }
                self.missingAvatarFiles.remove(fileName)
                let oldFileName = self.accounts[index].avatarImageFileName
                if oldFileName == fileName,
                   self.accounts[index].autoAvatarURLHash
                       == sourceURLHash {
                    return
                }
                var candidate = self.accounts
                candidate[index].avatarImageFileName = fileName
                candidate[index].avatarImageSource = .auto
                candidate[index].autoAvatarURLHash = sourceURLHash
                // File cleanup waits for the durable outcome:
                // deleting the old image for a save that rolls
                // back would leave the restored account
                // pointing at a missing file.
                self.commit(
                    accounts: candidate,
                    selectedID: self.selectedAccountID,
                    nextSeq: self.nextSeq
                ) { [weak self] success in
                    guard let self else { return }
                    if success {
                        if let oldFileName, oldFileName != fileName {
                            self.deleteAvatarImage(fileName: oldFileName)
                        }
                    } else if fileName != oldFileName {
                        self.deleteAvatarImage(fileName: fileName)
                    }
                }
            }
        }
    }

    /// Directory URL for detached avatar IO (export/import);
    /// resolving it on the main actor once avoids search-path
    /// queries and directory creation off-main.
    var avatarDirectoryURL: URL { avatarsDirectory }

    /// Content-addressed avatar file: `<accountID>-<SHA256 hex>.<ext>`.
    /// Static so import preparation can hash/write detached;
    /// the instance wrapper maintains the missing-file cache.
    nonisolated static func saveAvatarImage(
        data: Data, accountID: UUID, extension ext: String,
        directory: URL
    ) -> String? {
        // Writer-side cap, not only caller checks: an
        // oversized avatar must never land on disk.
        guard !data.isEmpty, data.count <= 5 * 1024 * 1024 else {
            return nil
        }
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02X", $0) }.joined()
        let safeExtension = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        let fileName = "\(accountID.uuidString)-\(hex).\(safeExtension.isEmpty ? "jpg" : safeExtension)"
        let url = directory.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: url.path) {
                // Content-addressed name is not proof of
                // content: a truncated/replaced file at this
                // path was trusted forever. Verify size and
                // hash; rewrite atomically on any mismatch.
                let existing = boundedRead(
                    url, limit: max(data.count, 1)
                )
                if existing != data {
                    try data.write(to: url, options: [.atomic])
                }
            } else {
                try data.write(to: url, options: [.atomic])
            }
            return fileName
        } catch {
            return nil
        }
    }

    private func saveAvatarImage(data: Data, accountID: UUID, extension ext: String) -> String? {
        let fileName = Self.saveAvatarImage(
            data: data, accountID: accountID, extension: ext,
            directory: avatarsDirectory
        )
        if let fileName {
            missingAvatarFiles.remove(fileName)
        }
        return fileName
    }

    private func deleteAvatarImage(fileName: String) {
        // Same-name protection: another live/durable/in-flight
        // account may reference this exact file (crafted or
        // duplicated record); deleting it would strip that
        // account's avatar. Only delete when unreferenced.
        let referenced = accounts.contains {
                $0.avatarImageFileName == fileName
            }
            || (durableSnapshot?.accounts.contains {
                $0.avatarImageFileName == fileName
            } ?? false)
            || inFlightJobs.values.contains { job in
                job.snapshot.accounts.contains {
                    $0.avatarImageFileName == fileName
                }
            }
        guard !referenced else { return }
        avatarCache.removeValue(forKey: fileName)
        rememberMissingAvatar(fileName)
        try? fileManager.removeItem(
            at: avatarsDirectory.appendingPathComponent((fileName as NSString).lastPathComponent)
        )
    }

    /// Removes avatar files no account references (deleted
    /// accounts, rolled-back imports/edits), with a one-day
    /// grace period so an in-flight write is never reaped.
    /// Skipped on a frozen/incomplete load, where missing
    /// accounts may still reference their files.
    private func pruneOrphanAvatarFiles() {
        guard loadFailure == nil, !backupRotationFrozen else {
            return
        }
        let referenced = Set(
            accounts.compactMap(\.avatarImageFileName)
        )
        let directory = avatarsDirectory
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(
                atPath: directory.path
            ) else { return }
            let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
            for name in names.prefix(5_000)
            where !referenced.contains(name) {
                let url = directory.appendingPathComponent(name)
                let modified = (try? fm.attributesOfItem(
                    atPath: url.path
                )[.modificationDate] as? Date) ?? .distantPast
                if modified < cutoff {
                    try? fm.removeItem(at: url)
                }
            }
        }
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

    func avatarImageData(fileName: String) -> Data? {
        let url = avatarsDirectory.appendingPathComponent(
            (fileName as NSString).lastPathComponent
        )
        // Avatars are capped at 5MB everywhere they are written;
        // refuse to load anything larger (replaced/corrupt file)
        // into memory for display or export.
        guard let data = Self.boundedRead(
                  url, limit: 5 * 1024 * 1024
              ), !data.isEmpty else {
            return nil
        }
        return data
    }

    /// Display avatar, downsampled to at most 192px (largest tile
    /// is 64pt) via ImageIO thumbnailing, which decodes at target
    /// size instead of materialising the full image -- imported
    /// avatars can be up to 5MB / thousands of pixels, and this is
    /// called from view bodies on the main actor. Cached by the
    /// content-addressed file name; misses are negative-cached so
    /// a missing file is not re-stat'ed on every render.
    ///
    /// Every cache miss decodes off the main thread and
    /// returns nil for now (letter placeholder); the tile
    /// re-renders when avatarCacheVersion bumps. This used to
    /// decode small files synchronously in view bodies to
    /// avoid a letter flash, but that put a stat + file read
    /// + ImageIO decode per visible tile on the launch path
    /// (and on every account-bar rebuild after eviction).
    /// A brief placeholder is cheaper than main-thread IO in
    /// `body`; the async load is bounded and negative-cached
    /// exactly as before.
    func avatarImage(for account: Account) -> UIImage? {
        guard let fileName = account.avatarImageFileName else { return nil }
        return avatarImage(fileName: fileName)
    }

    func avatarImage(fileName: String) -> UIImage? {
        if let cached = avatarCache[fileName] {
            return cached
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
            // Bounded read: the size check that routed here
            // can race a replaced file; never load an
            // unbounded avatar into memory to thumbnail it.
            let data = AccountStore.boundedRead(
                url, limit: 5 * 1024 * 1024
            ).flatMap { $0.isEmpty ? nil : $0 }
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
                self.avatarCacheVersion += 1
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
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let thumbnail = CGImageSourceCreateThumbnailAtIndex(
               source, 0, options as CFDictionary
           ) {
            return UIImage(cgImage: thumbnail, scale: 3, orientation: .up)
        }
        // Full-size fallback only for small data: UIImage(data:)
        // on a multi-MB import materialised the whole bitmap on
        // the main thread just to fill a 44pt tile. Large data
        // ImageIO cannot thumbnail is treated as missing.
        guard data.count <= 512 * 1024 else { return nil }
        return UIImage(data: data)
    }

    private func defaultAccountName(index: Int) -> String {
        L10n.resolvedLanguage(.system) == .zh ? "账号 \(index)" : "Account \(index)"
    }
}
