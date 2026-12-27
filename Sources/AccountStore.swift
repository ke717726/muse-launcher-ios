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

    /// Hard cap on stored accounts. Loading truncates beyond this and
    /// flags the load as incomplete; committing beyond it is refused
    /// outright so the app never writes a file it would truncate on
    /// the next launch.
    private static let maxStoredAccounts = 500

    /// Hard cap on accounts.json itself, enforced on both sides:
    /// loading refuses anything larger, and commit() refuses to
    /// write anything larger (dropping list_corrupt, then
    /// list_prev, first). Without the write side the file could
    /// grow past the load cap -- list + list_prev + list_corrupt
    /// triple the account data -- and lock the app out of its own
    /// data on the next launch.
    private static let maxAccountsFileSize = 16 * 1024 * 1024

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
        load()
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
        themeMode = state.themeMode
        languageMode = state.languageMode
        autoApproveLevel = state.autoApproveLevel
        lastUpdateCheckAt = state.lastUpdateCheckAt
        pendingListPrev = state.listPrev
        pendingListCorrupt = state.listCorrupt
        backupRotationFrozen = state.incompleteData
        workGroups = state.workGroups
        mergedThreads = state.mergedThreads
        taskBoardEnabled = state.taskBoardEnabled
        liquidGlassEnabled = state.liquidGlassEnabled
    }

    private var pendingListPrev: String?
    private var pendingListCorrupt: String?

    private func readState(from url: URL) throws -> LoadedState {
        if let size = fileSize(at: url), size > Self.maxAccountsFileSize {
            throw CocoaError(.fileReadCorruptFile)
        }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxAccountsFileSize,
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
                    guard parsed.accounts.count < Self.maxStoredAccounts else {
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
        let nextSeq = max(maxSeq + 1, max(1, persistedNext))

        var selected: UUID?
        if let current = root["currentId"] as? String,
           let uuid = UUID(uuidString: current),
           loadedAccounts.contains(where: { $0.id == uuid }) {
            selected = uuid
        } else {
            selected = loadedAccounts.first?.id
        }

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
            workGroups: Self.decodeWorkGroups(root["workGroups"] as? String),
            mergedThreads: Self.decodeMergedThreads(root["mergedThreads"] as? String),
            taskBoardEnabled: root["taskBoardEnabled"] as? Bool ?? false,
            liquidGlassEnabled: root["liquidGlassEnabled"] as? Bool ?? true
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
        if rawArray.count > Self.maxStoredAccounts {
            parsed.skippedEntries = true
        }
        for (index, entry) in rawArray.enumerated() {
            let object = entry as? [String: Any]
            let entryID = (object?["id"] as? String)
                .flatMap(UUID.init(uuidString:))
            // Accounts are only constructed within the cap;
            // entries past it are still accounted for by ID so
            // they can be merged back if room frees up.
            if index < Self.maxStoredAccounts,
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
                    seq: (object["seq"] as? NSNumber)?.int64Value ?? 0,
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
                    colorHex: String(
                        (object["colorHex"] as? String ?? AccountPalette.colors[0])
                            .prefix(16)
                    ),
                    tags: Array((object["tags"] as? [String] ?? [])
                        .prefix(20).map { String($0.prefix(32)) }),
                    proxySettings: Self.proxySettings(from: object, accountID: id),
                    forceProxy: (object["forceProxy"] as? Bool ?? false)
                        || Self.hasUnparseableProxyTrace(object)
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

    /// Reads structured proxy fields, falling back to the legacy full
    /// URL. A password embedded in a legacy URL is moved to the Keychain
    /// here so it never survives in accounts.json after the next write.
    /// True when stored data shows a proxy was configured but it
    /// no longer parses; such accounts must fail closed, not
    /// silently downgrade to a direct connection.
    private static func hasUnparseableProxyTrace(_ object: [String: Any]) -> Bool {
        if let legacy = object["proxy"] as? String, !legacy.isEmpty {
            return ProxySettings.parse(legacy)?.settings == nil
        }
        let hasStructured = object["proxyScheme"] != nil || object["proxyHost"] != nil
        guard hasStructured else { return false }
        guard let schemeText = object["proxyScheme"] as? String,
              let scheme = ProxySettings.Scheme(rawValue: schemeText),
              let host = object["proxyHost"] as? String else { return true }
        let settings = ProxySettings(
            scheme: scheme, host: host,
            port: (object["proxyPort"] as? NSNumber)?.intValue ?? scheme.defaultPort,
            username: object["proxyUsername"] as? String ?? ""
        )
        return !settings.isValid
    }

    private static func proxySettings(
        from object: [String: Any],
        accountID: UUID
    ) -> ProxySettings? {
        if let schemeText = object["proxyScheme"] as? String,
           let scheme = ProxySettings.Scheme(rawValue: schemeText),
           let host = object["proxyHost"] as? String {
            let settings = ProxySettings(
                scheme: scheme,
                host: host,
                port: (object["proxyPort"] as? NSNumber)?.intValue ?? scheme.defaultPort,
                username: String(
                    (object["proxyUsername"] as? String ?? "").prefix(256)
                )
            )
            return settings.isValid ? settings : nil
        }
        guard let legacy = object["proxy"] as? String, !legacy.isEmpty,
              let parsed = ProxySettings.parse(legacy) else {
            return nil
        }
        // Migrate a legacy embedded password only into an empty
        // Keychain slot: parsing list_prev / a backup generation
        // must never overwrite a newer password already stored
        // for this account with the older embedded one.
        if !parsed.password.isEmpty,
           ProxyCredentialStore.password(for: accountID).isEmpty {
            ProxyCredentialStore.setPassword(parsed.password, for: accountID)
        }
        return parsed.settings
    }

    /// Tolerant decoders: damaged group/thread data degrades to empty
    /// instead of blocking account loading.
    private static func decodeWorkGroups(_ raw: String?) -> [WorkGroup] {
        guard let raw, raw.count <= 4 * 1024 * 1024,
              let data = raw.data(using: .utf8),
              let groups = try? JSONDecoder().decode([WorkGroup].self, from: data) else {
            return []
        }
        return Array(groups.prefix(100)).map { group in
            var group = group
            group.name = String(group.name.prefix(64))
            group.memberIDs = Array(group.memberIDs.prefix(500))
            group.colorHex = String(group.colorHex.prefix(16))
            group.tags = Array(group.tags.prefix(20).map { String($0.prefix(32)) })
            return group
        }
    }

    private static func decodeMergedThreads(_ raw: String?) -> [MergedThreadRecord] {
        guard let raw, raw.count <= 8 * 1024 * 1024,
              let data = raw.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let threads = try? decoder.decode([MergedThreadRecord].self, from: data) else {
            return []
        }
        return Array(threads.prefix(1000)).map { record in
            var record = record
            record.accountName = String(record.accountName.prefix(64))
            record.title = String(record.title.prefix(200))
            record.urlString = String(record.urlString.prefix(2048))
            return record
        }
    }

    private func migrateFromUserDefaults() -> Bool {
        struct LegacyAccount: Codable {
            var id: UUID
            var name: String
            var colorHex: String
        }
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: "accounts.v1"),
              let legacy = try? JSONDecoder().decode([LegacyAccount].self, from: data),
              !legacy.isEmpty else {
            return false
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

    private func archiveCorruptFile(_ url: URL) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = supportDirectory.appendingPathComponent(
            "accounts.json.corrupt.\(stamp)-\(UUID().uuidString.prefix(8))"
        )
        try? fileManager.copyItem(at: url, to: destination)
    }

    // MARK: - Persisting

    private func serializeState(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        groups candidateGroups: [WorkGroup]? = nil,
        threads candidateThreads: [MergedThreadRecord]? = nil,
        taskBoard candidateTaskBoard: Bool? = nil,
        backupFreeze: Bool = false,
        includeListPrev: Bool = true,
        includeListCorrupt: Bool = true
    ) -> (data: Data, list: String)? {
        let inner: [[String: Any]] = candidateAccounts.map { account in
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
            "nextId": NSNumber(value: candidateNextSeq),
            "currentId": selectedID?.uuidString ?? "",
            "themeMode": themeMode.rawValue,
            "language": languageMode.rawValue,
            "autoApproveLevel": NSNumber(value: autoApproveLevel),
            "autoApprove": autoApproveLevel > 0,
            "taskBoardEnabled": candidateTaskBoard ?? taskBoardEnabled,
            "liquidGlassEnabled": liquidGlassEnabled,
            "lastUpdateCheckAt": NSNumber(value: lastUpdateCheckAt)
        ]
        if let groupsData = try? JSONEncoder().encode(candidateGroups ?? workGroups),
           let groupsString = String(data: groupsData, encoding: .utf8) {
            root["workGroups"] = groupsString
        }
        let threadEncoder = JSONEncoder()
        threadEncoder.dateEncodingStrategy = .iso8601
        if let threadsData = try? threadEncoder.encode(candidateThreads ?? mergedThreads),
           let threadsString = String(data: threadsData, encoding: .utf8) {
            root["mergedThreads"] = threadsString
        }
        if includeListPrev, let pendingListPrev {
            root["list_prev"] = pendingListPrev
        }
        if includeListCorrupt, let pendingListCorrupt {
            root["list_corrupt"] = pendingListCorrupt
        }
        if backupFreeze {
            // Persisted freeze: this main derives from an
            // incomplete load, so no future commit (this launch
            // or later) may rotate it into the backup
            // generations until the data is provably complete
            // or the user explicitly starts fresh.
            root["backupFreeze"] = true
        }
        // Compact (no .prettyPrinted): every settings toggle runs
        // this on the main actor, and pretty-printing roughly
        // doubles the bytes serialized, fsynced and later re-parsed
        // for the backup snapshot. Parsers read either form.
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
    private func atomicWrite(_ data: Data, to url: URL) throws {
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
        if loadFailure != nil, !allowLoadFailureOverwrite {
            return false
        }
        // Strict write validation. The count cap mirrors the load cap:
        // writing more would silently truncate on the next launch.
        guard candidateAccounts.count <= Self.maxStoredAccounts else {
            saveError = accountLimitMessage()
            return false
        }
        var seen = Set<UUID>()
        for account in candidateAccounts {
            guard seen.insert(account.id).inserted,
                  !account.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                saveError = t("save_failed")
                return false
            }
        }
        // The previous good list becomes list_prev in this same write,
        // but only when the on-disk main list is complete. Otherwise
        // (truncated/damaged/missing main, e.g. the first write after
        // recovering from a backup) the existing list_prev is preserved
        // untouched instead of being replaced by an incomplete list.
        let frozen = backupRotationFrozen && !clearBackupFreeze
        let diskMain = diskMainSnapshot()
        // clearBackupFreeze (explicit fresh start) must not let
        // the discarded disk list back in as list_prev either.
        if !frozen, !clearBackupFreeze,
           let diskMain, diskMain.isComplete {
            pendingListPrev = diskMain.list
        }
        // Size self-lock guard: never write a main file the loader
        // would refuse. Shed the diagnostic list_corrupt first,
        // then list_prev (the .bak generations still hold complete
        // copies); if the bare state is still over the cap, fail
        // the commit before rotating or touching the main file.
        var droppedListCorrupt = false
        var droppedListPrev = false
        var serialized = serializeState(
            accounts: candidateAccounts,
            selectedID: selectedID,
            nextSeq: candidateNextSeq,
            groups: candidateGroups,
            threads: candidateThreads,
            taskBoard: candidateTaskBoard,
            backupFreeze: frozen
        )
        if let current = serialized, current.data.count > Self.maxAccountsFileSize {
            droppedListCorrupt = true
            serialized = serializeState(
                accounts: candidateAccounts,
                selectedID: selectedID,
                nextSeq: candidateNextSeq,
                groups: candidateGroups,
                threads: candidateThreads,
                taskBoard: candidateTaskBoard,
                backupFreeze: frozen,
                includeListCorrupt: false
            )
        }
        if let current = serialized, current.data.count > Self.maxAccountsFileSize {
            droppedListPrev = true
            serialized = serializeState(
                accounts: candidateAccounts,
                selectedID: selectedID,
                nextSeq: candidateNextSeq,
                groups: candidateGroups,
                threads: candidateThreads,
                taskBoard: candidateTaskBoard,
                backupFreeze: frozen,
                includeListPrev: false,
                includeListCorrupt: false
            )
        }
        guard let serialized,
              serialized.data.count <= Self.maxAccountsFileSize else {
            saveError = t("save_failed")
            return false
        }
        // Write dedupe: identical bytes already on disk (repeat
        // persist with no intervening change) skip the backup
        // rotation and the fsync entirely; publishing below
        // still runs so in-memory state stays authoritative.
        let alreadyOnDisk = diskMain?.data == serialized.data
        do {
            if !alreadyOnDisk {
            // Back up the disk file byte-for-byte, never a
            // re-serialization of memory: memory may be a truncated
            // load, or ahead of disk (settings mutated before
            // persist, lightweight selection). An incomplete disk
            // main is not rotated at all, keeping every complete
            // backup generation intact. A frozen (known-incomplete)
            // state never rotates, however complete the disk main
            // looks syntactically. The explicit fresh start does
            // not rotate either: the discarded damaged main must
            // not enter (or push out) the backup generations,
            // which stay untouched for salvage.
            if !frozen, !allowLoadFailureOverwrite,
               let diskMain, diskMain.isComplete {
                try rotateBackups(replacingWith: diskMain.data)
            }
            try atomicWrite(serialized.data, to: mainFileURL)
            }
        } catch {
            saveError = t("save_failed")
            return false
        }
        // Publish only real changes: a settings-only persist used
        // to fire objectWillChange half a dozen times with equal
        // values, re-rendering every observer (ContentView, the
        // open sheet, every avatar) per assignment.
        if accounts != candidateAccounts { accounts = candidateAccounts }
        if selectedAccountID != selectedID { selectedAccountID = selectedID }
        nextSeq = candidateNextSeq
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
        // The file just landed is the next commit's disk snapshot;
        // cache it (keyed by size+mtime) so that commit does not
        // re-read and re-parse the whole file on the main actor.
        cacheDiskMainSnapshot(
            DiskMainSnapshot(
                data: serialized.data, list: serialized.list, isComplete: true
            )
        )
        if droppedListCorrupt {
            pendingListCorrupt = nil
        }
        if droppedListPrev {
            pendingListPrev = nil
        }
        // The full write just landed with this selection as
        // `currentId`; mirror it so the lightweight startup override
        // cannot resurrect a pre-commit selection.
        persistLightweightCurrentID(selectedID)
        // Migrated state is now proven on disk; the legacy keys
        // may finally be removed (never before this point).
        if pendingLegacyCleanup {
            removeLegacyMigrationKeys()
        }
        // This write already serialized the current mergedThreads
        // (or a candidateThreads derived from / superseding it),
        // so a debounced scan flush would only rewrite identical
        // bytes. Cancel it; on commit failure the pending flush
        // stays scheduled and retries with the in-memory records.
        pendingThreadScanCommit?.cancel()
        pendingThreadScanCommit = nil
        // Same for a coalesced settings persist: this write
        // already serialized the current settings.
        pendingSettingsPersist?.cancel()
        pendingSettingsPersist = nil
        return true
    }

    /// The main file as it currently sits on disk, plus whether its
    /// account list would load completely (no truncation, no skipped
    /// entries). Nil when the file is missing or structurally unreadable.
    private struct DiskMainSnapshot {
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

    private func diskMainStat() -> (size: Int, modified: Date)? {
        let attributes = try? fileManager.attributesOfItem(atPath: mainFileURL.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue,
              let modified = attributes?[.modificationDate] as? Date else {
            return nil
        }
        return (size: size, modified: modified)
    }

    private func cacheDiskMainSnapshot(_ snapshot: DiskMainSnapshot) {
        if let stat = diskMainStat(), stat.size == snapshot.data.count {
            cachedDiskMain = (size: stat.size, modified: stat.modified, snapshot: snapshot)
        } else {
            cachedDiskMain = nil
        }
    }

    private func diskMainSnapshot() -> DiskMainSnapshot? {
        let stat = diskMainStat()
        if let stat, stat.size > Self.maxAccountsFileSize {
            return nil
        }
        if let stat, let cached = cachedDiskMain,
           cached.size == stat.size, cached.modified == stat.modified {
            return cached.snapshot
        }
        guard let data = try? Data(contentsOf: mainFileURL),
              data.count <= Self.maxAccountsFileSize,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["list"] as? String else {
            cachedDiskMain = nil
            return nil
        }
        let snapshot = DiskMainSnapshot(
            data: data,
            list: list,
            isComplete: Self.accountListIsComplete(list)
        )
        if let stat, stat.size == data.count {
            cachedDiskMain = (size: stat.size, modified: stat.modified, snapshot: snapshot)
        }
        return snapshot
    }

    /// Lightweight completeness mirror of `parseAccountList`'s entry
    /// validity (valid unique ID, non-empty name, within the cap)
    /// without constructing accounts or touching the Keychain. Keep
    /// the two in sync: a list this calls complete must parse with
    /// `skipped == false`, and vice versa.
    private static func accountListIsComplete(_ listString: String) -> Bool {
        guard let data = listString.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any],
              rawArray.count <= maxStoredAccounts else {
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

    private func rotateBackups(replacingWith diskMainData: Data) throws {
        // Same disk main as last rotation (e.g. a commit retried
        // after a later step failed): shifting the generations
        // again would only duplicate them. Skip while .bak
        // still exists.
        if lastRotatedMainData == diskMainData,
           fileManager.fileExists(atPath: backupFileURL.path) {
            return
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
        try installBackupGeneration(diskMainData: diskMainData)
        lastRotatedMainData = diskMainData
    }

    /// Installs the current disk main as the new `.bak` generation
    /// by hard-linking it instead of rewriting its bytes: the main
    /// file's content was already fsynced when it was written, so
    /// a second full write + fsync per commit bought no extra
    /// durability. Sharing the inode is safe because the main file
    /// is only ever replaced by rename (atomicWrite), never written
    /// in place: the new main lands on a fresh inode and `.bak`
    /// keeps the old one untouched; if the main write then fails,
    /// both names still point at the same complete old file. The
    /// link also captures the disk file byte-for-byte even if the
    /// cached snapshot were stale. Falls back to the previous
    /// copy-write when linking is impossible (main vanished after
    /// the snapshot, filesystem without hard links), preserving
    /// the old rotation semantics exactly.
    private func installBackupGeneration(diskMainData: Data) throws {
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
        // Keychain first, config second (same rule as
        // updateAccount): committing the proxy endpoint before the
        // password lands -- or keeping the account when the
        // password write fails -- leaves a persisted account whose
        // proxy silently runs without its credential.
        let newPassword = draft.proxyEnabled ? draft.proxyPassword : ""
        guard ProxyCredentialStore.setPassword(newPassword, for: account.id) else {
            saveError = t("proxy_password_save_failed")
            if let fileName = account.avatarImageFileName {
                deleteAvatarImage(fileName: fileName)
            }
            return nil
        }
        var candidate = accounts
        candidate.append(account)
        guard commit(accounts: candidate, selectedID: account.id, nextSeq: nextSeq + 1) else {
            ProxyCredentialStore.clearPassword(for: account.id)
            if let fileName = account.avatarImageFileName {
                deleteAvatarImage(fileName: fileName)
            }
            return nil
        }
        proxyRevision += 1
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
        let oldProxySettings = account.proxySettings
        let oldForceProxy = account.forceProxy
        let oldProxyPassword = ProxyCredentialStore.password(for: id)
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

        // Keychain first, config second: persisting the new proxy
        // host while the Keychain still holds the old password
        // would pair (and send) the old password to the new host
        // on the next web-view rebuild, or after a kill in
        // between. If the password cannot be written, nothing is
        // persisted and the old host+password pair stays intact.
        let newPassword = draft.proxyEnabled ? draft.proxyPassword : ""
        let passwordChanged = oldProxyPassword != newPassword
        if passwordChanged,
           !ProxyCredentialStore.setPassword(newPassword, for: id) {
            saveError = t("proxy_password_save_failed")
            if let newFileName {
                deleteAvatarImage(fileName: newFileName)
            }
            return false
        }
        guard commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq) else {
            // Roll the Keychain back so it matches the config
            // still on disk. If even that fails, the mismatch is
            // surfaced instead of silently pairing the new
            // password with the old host.
            if passwordChanged,
               !ProxyCredentialStore.setPassword(oldProxyPassword, for: id) {
                saveError = t("proxy_password_save_failed")
            }
            if let newFileName {
                deleteAvatarImage(fileName: newFileName)
            }
            return false
        }
        // Clean up the replaced/removed image only after a successful save.
        if let old = draft.existingAvatarImageFileName, old != account.avatarImageFileName {
            deleteAvatarImage(fileName: old)
        }
        if oldProxySettings != account.proxySettings || passwordChanged
            || oldForceProxy != account.forceProxy {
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
        guard commit(
            accounts: candidate,
            selectedID: newSelection,
            nextSeq: nextSeq,
            groups: candidateGroups,
            threads: candidateThreads
        ) else {
            return
        }
        loginStates.removeValue(forKey: id)
        // Surface credential-cleanup failures instead of silently
        // leaving session cookies / the proxy password in the
        // Keychain for a deleted account.
        let pendingCleared = CredentialService.clearPendingCookies(for: id)
        let passwordCleared = ProxyCredentialStore.setPassword("", for: id)
        if !pendingCleared || !passwordCleared {
            saveError = t("save_failed")
        }
        if let fileName = removed.avatarImageFileName {
            deleteAvatarImage(fileName: fileName)
        }
        // Delete the persistent data store immediately, retrying
        // while WebKit still holds it (SwiftUI may not have
        // dropped the web view yet -- that release race is what
        // the old fixed 500 ms delay papered over, and killing
        // the app inside that window left the deleted account's
        // cookies/site data on disk forever). First attempt now,
        // then short retries; a background task keeps the cleanup
        // alive if the user backgrounds the app mid-retry.
        // Explicit @MainActor: WKWebsiteDataStore.remove(forIdentifier:)
        // must not run on a background executor.
        Task { @MainActor in
            var backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "delete-account-data-store"
            )
            defer {
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                    backgroundTask = .invalid
                }
            }
            // Proxied accounts live on a rotated identifier;
            // remove it and the base store, then the mapping.
            let rotatedID = CookieService.currentIdentifier(for: id)
            CookieService.clearCurrentIdentifier(for: id)
            var removed = false
            for attempt in 0..<8 {
                do {
                    try await WKWebsiteDataStore.remove(forIdentifier: id)
                    if rotatedID != id {
                        try await WKWebsiteDataStore.remove(
                            forIdentifier: rotatedID
                        )
                    }
                    removed = true
                    break
                } catch {
                    if attempt < 7 {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
            }
            if !removed, saveError == nil {
                let isChinese = (languageMode == .system
                    ? Self.systemLanguage : languageMode) == .zh
                saveError = isChinese
                    ? "账号已删除，但其网页数据清理失败，残留数据可能仍在设备上。"
                    : "The account was deleted, but its web data could not be removed and may remain on this device."
            }
        }
    }

    func moveAccounts(fromOffsets: IndexSet, toOffset: Int) {
        var candidate = accounts
        candidate.move(fromOffsets: fromOffsets, toOffset: toOffset)
        commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    /// Appends imported accounts with fresh IDs; never overwrites existing
    /// accounts and keeps the current selection (unless the list was empty).
    func importAccounts(_ imported: [CredentialService.ImportedAccount]) -> [Account] {
        // Pre-check the account cap before writing any avatar or
        // Keychain entry: without it an over-cap import did all
        // that work, failed at commit with a generic save error,
        // and the UI reported "imported: 0" with no mention of
        // the 500-account limit. All-or-nothing, as before.
        let effectiveImportCount = min(imported.count, 200)
        guard accounts.count + effectiveImportCount
                <= Self.maxStoredAccounts else {
            saveError = accountLimitMessage(importing: effectiveImportCount)
            return []
        }
        var candidate = accounts
        var created: [Account] = []
        var seq = nextSeq
        var writtenFiles: [String] = []
        var importedPasswords: [(UUID, String)] = []
        var sawInvalidProxy = false

        for item in imported.prefix(200) {
            let archive = item.archive
            let parsedProxy = ProxySettings.parse(archive.proxy)
            if parsedProxy == nil, !archive.proxy.isEmpty {
                sawInvalidProxy = true
            }
            // Archive names/tags may be far larger than the local
            // caps (validator allows 1024/100x256); clip to local
            // limits so imports cannot bloat accounts.json toward
            // its load cap. An empty archive name gets a default
            // instead of failing the whole import at commit.
            let trimmedArchiveName = archive.name
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let importedName = trimmedArchiveName.isEmpty
                ? defaultAccountName(index: Int(seq))
                : String(trimmedArchiveName.prefix(16))
            var account = Account(
                seq: seq,
                name: importedName,
                // A default-looking archive name stays automatic so the
                // detected identity can take over the display; anything
                // else counts as user-chosen on the source device.
                nameIsCustom: !Account.isDefaultName(importedName),
                avatarText: String(archive.avatar.prefix(2)),
                colorHex: AccountPalette.colors[candidate.count % AccountPalette.colors.count],
                tags: Array(archive.tags.prefix(20).map {
                    String($0.prefix(32))
                }),
                proxySettings: parsedProxy?.settings,
                forceProxy: archive.forceProxy || (parsedProxy == nil && !archive.proxy.isEmpty)
            )
            if let parsedProxy, parsedProxy.settings != nil {
                importedPasswords.append((account.id, parsedProxy.password))
            }
            seq += 1
            if let imageData = item.avatarImageData, imageData.count <= 5 * 1024 * 1024 {
                let ext = archive.avatarExtension
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    .lowercased()
                if let fileName = saveAvatarImage(
                    data: imageData,
                    accountID: account.id,
                    extension: ext.isEmpty ? "jpg" : ext
                ) {
                    account.avatarImageFileName = fileName
                    // Imported images are user-chosen on the source
                    // device; automatic fetching must not replace
                    // them (restore-auto in the edit sheet opts back).
                    account.avatarImageSource = .custom
                    writtenFiles.append(fileName)
                }
            }
            candidate.append(account)
            created.append(account)
        }

        // Keychain first, config second (same rule as
        // updateAccount): if any imported proxy password cannot be
        // stored, abort the whole import before committing, rather
        // than persisting accounts whose proxies run without their
        // credentials. Roll back every password/avatar written so
        // far on any failure.
        var writtenPasswordIDs: [UUID] = []
        for (accountID, password) in importedPasswords {
            guard ProxyCredentialStore.setPassword(password, for: accountID) else {
                writtenPasswordIDs.forEach {
                    ProxyCredentialStore.clearPassword(for: $0)
                }
                writtenFiles.forEach { deleteAvatarImage(fileName: $0) }
                saveError = t("proxy_password_save_failed")
                return []
            }
            writtenPasswordIDs.append(accountID)
        }
        let selection = selectedAccountID ?? created.first?.id
        guard commit(accounts: candidate, selectedID: selection, nextSeq: seq) else {
            writtenPasswordIDs.forEach {
                ProxyCredentialStore.clearPassword(for: $0)
            }
            writtenFiles.forEach { deleteAvatarImage(fileName: $0) }
            return []
        }
        if sawInvalidProxy {
            saveError = t("proxy_invalid_imported")
        }
        if !importedPasswords.isEmpty {
            proxyRevision += 1
        }
        return created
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
    private var pendingThreadScanCommit: Task<Void, Never>?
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
        pendingThreadScanCommit?.cancel()
        pendingThreadScanCommit = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: Self.threadScanCommitDelayNanoseconds
            )
            guard !Task.isCancelled, let self else { return }
            self.pendingThreadScanCommit = nil
            self.commit(
                accounts: self.accounts,
                selectedID: self.selectedAccountID,
                nextSeq: self.nextSeq,
                threads: self.mergedThreads
            )
        }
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
        themeMode = mode
        scheduleSettingsPersist()
    }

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

    func setLiquidGlassEnabled(_ enabled: Bool) {
        guard liquidGlassEnabled != enabled else { return }
        liquidGlassEnabled = enabled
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
    private var pendingSettingsPersist: Task<Void, Never>?

    private func scheduleSettingsPersist() {
        pendingSettingsPersist?.cancel()
        pendingSettingsPersist = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingSettingsPersist = nil
            self.persist()
        }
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

    func refreshLoginStates() {
        // Batch: one publish for the whole sweep. Per-account
        // assignment fired objectWillChange (whole-tree re-render,
        // including any open sheet) once per account as each
        // cookie-store read landed.
        let ids = accounts.map(\.id)
        Task { @MainActor in
            var next = loginStates
            for id in ids {
                let state = await CookieService.loginState(for: id)
                if next[id] != state { next[id] = state }
            }
            if next != loginStates { loginStates = next }
        }
    }

    func refreshLoginState(id: UUID) {
        Task { @MainActor in
            let state = await CookieService.loginState(for: id)
            if loginStates[id] != state { loginStates[id] = state }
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
    /// while the fetch was in flight always wins; an unchanged URL
    /// hash with the image already on disk is a no-op. Persists
    /// through the normal commit path and deletes the replaced
    /// file only after a successful save.
    func applyAutoAvatar(
        id: UUID, imageData: Data, imageExtension: String, sourceURLHash: String
    ) {
        guard imageData.count <= 5 * 1024 * 1024,
              UIImage(data: imageData) != nil,
              let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].avatarImageSource == .auto else {
            return
        }
        if accounts[index].autoAvatarURLHash == sourceURLHash,
           let existing = accounts[index].avatarImageFileName,
           avatarImageFileExists(fileName: existing) {
            return
        }
        guard let fileName = saveAvatarImage(
            data: imageData, accountID: id, extension: imageExtension
        ) else {
            return
        }
        let oldFileName = accounts[index].avatarImageFileName
        var candidate = accounts
        candidate[index].avatarImageFileName = fileName
        candidate[index].avatarImageSource = .auto
        candidate[index].autoAvatarURLHash = sourceURLHash
        guard commit(
            accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq
        ) else {
            if fileName != oldFileName {
                deleteAvatarImage(fileName: fileName)
            }
            return
        }
        if let oldFileName, oldFileName != fileName {
            deleteAvatarImage(fileName: oldFileName)
        }
    }

    /// Content-addressed avatar file: `<accountID>-<SHA256 hex>.<ext>`.
    private func saveAvatarImage(data: Data, accountID: UUID, extension ext: String) -> String? {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02X", $0) }.joined()
        let safeExtension = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        let fileName = "\(accountID.uuidString)-\(hex).\(safeExtension.isEmpty ? "jpg" : safeExtension)"
        let url = avatarsDirectory.appendingPathComponent(fileName)
        do {
            if !fileManager.fileExists(atPath: url.path) {
                try data.write(to: url, options: [.atomic])
            }
            missingAvatarFiles.remove(fileName)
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

    func avatarImageData(fileName: String) -> Data? {
        let url = avatarsDirectory.appendingPathComponent(
            (fileName as NSString).lastPathComponent
        )
        // Avatars are capped at 5MB everywhere they are written;
        // refuse to load anything larger (replaced/corrupt file)
        // into memory for display or export.
        if let size = fileSize(at: url), size > 5 * 1024 * 1024 {
            return nil
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= 5 * 1024 * 1024 else {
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
    /// Cache misses for large files (>256KB) decode off the main
    /// thread and return nil for now (letter placeholder); the
    /// tile re-renders when avatarCacheVersion bumps. Small
    /// files -- the normalised auto avatars are a few KB --
    /// still decode synchronously so the account bar does not
    /// flash letters on every launch.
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
        if let size = fileSize(at: url), size > 256 * 1024 {
            loadAvatarAsync(fileName: fileName, url: url)
            return nil
        }
        guard let data = avatarImageData(fileName: fileName),
              let image = Self.downsampledAvatar(data) else {
            rememberMissingAvatar(fileName)
            return nil
        }
        cacheAvatar(image, fileName: fileName)
        return image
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
            let data = try? Data(contentsOf: url)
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
