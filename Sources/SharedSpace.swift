import Combine
import Foundation
import UniformTypeIdentifiers

// MARK: - Models

/// A shared space: a local file/text relay area bound to a fixed set of
/// accounts. The binding is chosen explicitly at creation/import time
/// and then locked (reference design, FEATURES.md section 1.6): to
/// change who can use a space, delete it and create a new one. Bound
/// account names are snapshotted so a deleted account still shows up
/// as a (dead) binding instead of silently widening access.
struct SharedSpace: Identifiable, Codable, Equatable, Sendable {
    struct BoundAccount: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
    }

    var id: UUID
    var name: String
    var colorHex: String
    var createdAt: Date
    var boundAccounts: [BoundAccount]

    var boundAccountIDs: Set<UUID> {
        Set(boundAccounts.map(\.id))
    }

    func isBound(accountID: UUID) -> Bool {
        boundAccounts.contains { $0.id == accountID }
    }
}

enum SharedFileKind: String, Codable, Equatable, Sendable {
    case image
    case video
    case audio
    case document
    case text
    case archive
    case other

    var systemImage: String {
        switch self {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .document: return "doc.richtext"
        case .text: return "doc.text"
        case .archive: return "archivebox"
        case .other: return "doc"
        }
    }

    static func detect(fileName: String, mimeType: String) -> SharedFileKind {
        if mimeType.hasPrefix("image/") { return .image }
        if mimeType.hasPrefix("video/") { return .video }
        if mimeType.hasPrefix("audio/") { return .audio }
        if mimeType.hasPrefix("text/") || mimeType == "application/json" { return .text }
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "svg":
            return .image
        case "mp4", "mov", "m4v", "webm", "mkv", "avi":
            return .video
        case "mp3", "m4a", "wav", "aac", "ogg", "flac":
            return .audio
        case "txt", "md", "json", "csv", "log", "xml", "html", "htm":
            return .text
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "rtf":
            return .document
        case "zip", "tar", "gz", "tgz", "rar", "7z", "musecred", "musespace":
            return .archive
        default:
            return .other
        }
    }
}

/// One file (or pasted text) inside a shared space. The bytes live in
/// `SharedSpace/<spaceID>/files/<storedFileName>`; `fileName` is the
/// display name the user sees and can rename.
struct SharedFileEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var fileName: String
    var storedFileName: String
    var size: Int64
    var kind: SharedFileKind
    var mimeType: String
    var summary: String
    var sourceAccountID: UUID?
    var sourceAccountName: String?
    var createdAt: Date
}

// MARK: - Store

/// Owns shared spaces and their files.
///
/// Layout under Application Support:
///   SharedSpace/workspaces.json        index (spaces + bindings)
///   SharedSpace/<spaceID>/manifest.json  entry metadata
///   SharedSpace/<spaceID>/files/…        file bytes
/// Index and manifests are written atomically with a `.bak` rotation,
/// mirroring the accounts.json mechanism. A damaged manifest degrades
/// that one space to an empty (flagged) list instead of failing launch;
/// a damaged index falls back to its backup.
@MainActor
final class SharedSpaceStore: ObservableObject {
    @Published private(set) var spaces: [SharedSpace] = []
    @Published private(set) var entriesBySpace: [UUID: [SharedFileEntry]] = [:]
    /// Spaces whose manifest could not be read (files kept on disk).
    @Published private(set) var degradedSpaceIDs: Set<UUID> = []
    /// False until the background launch load lands. The
    /// index and every space manifest (up to 100 x 16MB)
    /// used to decode synchronously on the main actor in
    /// `init`, an extreme-case watchdog risk; now `init`
    /// returns immediately, mutations queue behind the load
    /// on the mutation lock, and the list shows a loading
    /// state instead of a false empty list.
    @Published private(set) var isLoaded = false
    /// Spaces whose manifest was recovered from
    /// `manifest.json.bak` at launch (main missing/damaged/
    /// incomplete). Rolling back is never silent: the detail
    /// view banners it, and the main manifest is rewritten
    /// from the recovered entries (damaged main archived,
    /// backup preserved) once load lands.
    @Published private(set) var recoveredSpaceIDs: Set<UUID> = []
    /// The space index itself was recovered from
    /// `workspaces.json.bak` at launch; bannered in the list
    /// and rewritten to the main file after load.
    @Published private(set) var indexRecoveredFromBackup = false
    @Published private(set) var isEnabled: Bool = true
    @Published var saveError: String?
    /// Import progress 0...1 while copying, nil when idle.
    @Published private(set) var importProgress: Double?
    @Published private(set) var importingName: String?
    /// Generation guard for progress callbacks: copy progress is
    /// reported from a detached task via a main-actor hop, so a
    /// callback queued before the copy finished could otherwise
    /// land after `importProgress` was cleared and leave a
    /// stale progress bar on screen forever. Every begin/clear
    /// bumps the generation; late callbacks for an older
    /// generation are dropped.
    private var importProgressGeneration = 0

    private func beginImportProgress(name: String) -> Int {
        importProgressGeneration += 1
        importingName = name
        importProgress = 0
        return importProgressGeneration
    }

    private func updateImportProgress(
        _ fraction: Double, generation: Int
    ) {
        guard generation == importProgressGeneration,
              importProgress != nil else { return }
        importProgress = fraction
    }

    private func clearImportProgress(generation: Int) {
        guard generation == importProgressGeneration else { return }
        importProgressGeneration += 1
        importProgress = nil
        importingName = nil
    }

    /// Outcome of a Bool/nil-shaped mutation, distinguishing a
    /// user/page cancellation from a real save failure so the
    /// UI never reports "save failed" for a cancelled rename,
    /// delete, create or feed.
    enum MutationOutcome: Equatable, Sendable {
        case success
        case cancelled
        case failed
    }

    enum CreateSpaceOutcome: Equatable, Sendable {
        case created(SharedSpace)
        case cancelled
        case failed
    }

    /// Runs synchronous heavy work detached (off the main
    /// actor) but propagates cancellation into it: a plain
    /// `Task.detached` never inherits the caller's cancellation,
    /// so page dismissal could not stop a 512MB build. The
    /// work itself must poll `Task.isCancelled` in its loops.
    ///
    /// Deliberately concrete overloads (P2-1): no generic
    /// async function and no cancellation-handler wrapper
    /// (same hazard class as the 1.5.5(22) FD74313F
    /// swift_task_dealloc crash). The caller polls every
    /// 10ms; on caller cancellation it cancels the detached
    /// task once and keeps polling until the work lands its
    /// result in the box, exactly as awaiting its value did.
    private final class DetachedInt64Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64?
        private var done = false
        func store(_ result: Int64?) {
            lock.lock(); value = result; done = true; lock.unlock()
        }
        func poll() -> (done: Bool, value: Int64?) {
            lock.lock(); defer { lock.unlock() }
            return (done, value)
        }
    }

    private final class DetachedFeedPayloadBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: FeedPayload?
        private var done = false
        func store(_ result: FeedPayload?) {
            lock.lock(); value = result; done = true; lock.unlock()
        }
        func poll() -> (done: Bool, value: FeedPayload?) {
            lock.lock(); defer { lock.unlock() }
            return (done, value)
        }
    }

    private final class DetachedExportBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<URL, ExportError>?
        func store(_ result: Result<URL, ExportError>) {
            lock.lock(); value = result; lock.unlock()
        }
        func poll() -> Result<URL, ExportError>? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    private final class DetachedSalvageBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: SalvageResult?
        func store(_ result: SalvageResult) {
            lock.lock(); value = result; lock.unlock()
        }
        func poll() -> SalvageResult? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    private final class DetachedImportBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<PendingSpaceImport, SpaceImportError>?
        func store(
            _ result: Result<PendingSpaceImport, SpaceImportError>
        ) {
            lock.lock(); value = result; lock.unlock()
        }
        func poll() -> Result<PendingSpaceImport, SpaceImportError>? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    nonisolated static func runCancellableDetached(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () -> Int64?
    ) async -> Int64? {
        let box = DetachedInt64Box()
        let task = Task.detached(priority: priority) {
            box.store(operation())
        }
        var cancelSent = false
        while true {
            let state = box.poll()
            if state.done { return state.value }
            if Task.isCancelled, !cancelSent {
                cancelSent = true
                task.cancel()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    nonisolated static func runCancellableDetached(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () -> FeedPayload?
    ) async -> FeedPayload? {
        let box = DetachedFeedPayloadBox()
        let task = Task.detached(priority: priority) {
            box.store(operation())
        }
        var cancelSent = false
        while true {
            let state = box.poll()
            if state.done { return state.value }
            if Task.isCancelled, !cancelSent {
                cancelSent = true
                task.cancel()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    nonisolated static func runCancellableDetached(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () -> Result<URL, ExportError>
    ) async -> Result<URL, ExportError> {
        let box = DetachedExportBox()
        let task = Task.detached(priority: priority) {
            box.store(operation())
        }
        var cancelSent = false
        while true {
            if let value = box.poll() { return value }
            if Task.isCancelled, !cancelSent {
                cancelSent = true
                task.cancel()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private nonisolated static func runCancellableDetached(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () -> SalvageResult
    ) async -> SalvageResult {
        let box = DetachedSalvageBox()
        let task = Task.detached(priority: priority) {
            box.store(operation())
        }
        var cancelSent = false
        while true {
            if let value = box.poll() { return value }
            if Task.isCancelled, !cancelSent {
                cancelSent = true
                task.cancel()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    nonisolated static func runCancellableDetached(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable ()
            -> Result<PendingSpaceImport, SpaceImportError>
    ) async -> Result<PendingSpaceImport, SpaceImportError> {
        let box = DetachedImportBox()
        let task = Task.detached(priority: priority) {
            box.store(operation())
        }
        var cancelSent = false
        while true {
            if let value = box.poll() { return value }
            if Task.isCancelled, !cancelSent {
                cancelSent = true
                task.cancel()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// fsyncs a directory so a newly created/renamed/removed
    /// entry inside it survives a crash. Throws on failure
    /// instead of swallowing it: callers that have not yet
    /// committed (file import) can still abort cleanly.
    nonisolated static func syncDirectoryThrowing(
        _ directory: URL
    ) throws {
        let handle = try FileHandle(forReadingFrom: directory)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
    }

    /// Best-effort variant for post-commit cleanup (unlinking
    /// an already-unreferenced file), where failing the whole
    /// operation after the manifest landed would desync
    /// memory from disk.
    nonisolated static func syncDirectoryBestEffort(
        _ directory: URL
    ) {
        try? syncDirectoryThrowing(directory)
    }

    /// Reference-design cap for a single stored file.
    nonisolated static let maxFileSize: Int64 = 256 * 1024 * 1024
    /// In-page JS feed cap (base64 through evaluateJavaScript).
    nonisolated static let maxFeedSize: Int64 = 10 * 1024 * 1024
    // nonisolated: read by the nonisolated background
    // loadSnapshot; MainActor-isolated statics there are a
    // compile error under strict concurrency.
    nonisolated static let maxSpaces = 100
    nonisolated static let maxEntriesPerSpace = 500
    /// Per-space total bytes cap, matching the export/import
    /// cap so a space can always be exported whole. Imports
    /// that would cross it are refused as space-full;
    /// pre-existing over-cap spaces stay readable/exportable
    /// per file, they just cannot grow.
    nonisolated static let maxTotalBytesPerSpace: Int64 = 512 * 1024 * 1024

    private let fileManager = FileManager.default

    /// Resolved once; was computed, so every fileURL/manifest
    /// lookup paid a search-path query + createDirectory syscall.
    private static var cachedRootDirectory: URL?
    private var rootDirectory: URL {
        if let cached = Self.cachedRootDirectory { return cached }
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("SharedSpace", isDirectory: true)
        // No createDirectory here: this getter runs on the main
        // actor (including at launch), and every writer creates
        // its parent directory on its background queue instead.
        // Reads of a not-yet-created directory simply miss.
        Self.cachedRootDirectory = dir
        return dir
    }

    private var indexFileURL: URL {
        rootDirectory.appendingPathComponent("workspaces.json")
    }

    private func spaceDirectory(_ spaceID: UUID) -> URL {
        rootDirectory.appendingPathComponent(spaceID.uuidString, isDirectory: true)
    }

    private func filesDirectory(_ spaceID: UUID) -> URL {
        spaceDirectory(spaceID).appendingPathComponent("files", isDirectory: true)
    }

    private func manifestFileURL(_ spaceID: UUID) -> URL {
        spaceDirectory(spaceID).appendingPathComponent("manifest.json")
    }

    func fileURL(spaceID: UUID, entry: SharedFileEntry) -> URL {
        filesDirectory(spaceID)
            .appendingPathComponent((entry.storedFileName as NSString).lastPathComponent)
    }

    init() {
        // Background launch load (see isLoaded): hold the
        // mutation lock from the start so every mutation /
        // feed / export queues FIFO behind the load instead
        // of acting on (or persisting over) the empty
        // not-yet-loaded state. setEnabled defers through
        // the same lock-release path as during a mutation.
        let loadToken = UUID()
        mutationLockOwner = loadToken
        let root = rootDirectory
        let pickDirectory = manualPickDirectory
        // Utility QoS: decoding every manifest must not
        // compete with first paint / first web view for CPU.
        // isLoaded stays false (loading placeholder, not a
        // false empty list) and the mutation lock queues every
        // mutation behind this load, so nothing can persist
        // over the not-yet-loaded state meanwhile. GCD, not
        // Task.detached (P3-7): the cold-launch load stays
        // off Swift Concurrency; only applying the snapshot
        // (which awaits index/manifest repair) hops back
        // through a main-actor Task.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snapshot = Self.loadSnapshot(root: root)
            DispatchQueue.main.async { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.applyLoadSnapshot(
                        snapshot,
                        loadToken: loadToken,
                        root: root,
                        pickDirectory: pickDirectory
                    )
                }
            }
        }
    }

    /// Applies the background load on the main actor, repairs
    /// any `.bak` recovery back into the main files, starts
    /// launch pruning, then releases the mutation lock so
    /// queued operations run against the loaded state.
    private func applyLoadSnapshot(
        _ snapshot: LoadSnapshot,
        loadToken: UUID,
        root: URL,
        pickDirectory: URL
    ) async {
        spaces = snapshot.spaces
        entriesBySpace = snapshot.entriesBySpace
        degradedSpaceIDs = snapshot.degradedSpaceIDs
        recoveredSpaceIDs = snapshot.recoveredSpaceIDs
        indexRecoveredFromBackup = snapshot.indexRecoveredFromBackup
        isEnabled = snapshot.isEnabled
        indexPersistenceBlocked = snapshot.indexPersistenceBlocked
        indexPruneSafe = snapshot.indexPruneSafe
        if let saveError = snapshot.saveError {
            self.saveError = saveError
        }
        isLoaded = true
        // Index repair: a backup-recovered index is rewritten
        // to the main file now (the writer archives the
        // damaged main aside and preserves `.bak`), instead
        // of leaving the main file corrupt until some later
        // mutation happens to persist.
        if indexRecoveredFromBackup, !indexPersistenceBlocked {
            _ = await persistIndex()
        }
        // Manifest repair, same idea per recovered space.
        for spaceID in recoveredSpaceIDs
        where !degradedSpaceIDs.contains(spaceID) {
            _ = await persistManifest(spaceID: spaceID)
        }
        // Staged feed/export copies live in Documents (visible
        // in Files) for manual picking; they are not an
        // archive. Prune stale ones at launch so sensitive
        // file copies do not accumulate indefinitely, detached
        // so deleting staged copies never blocks the UI.
        let knownSpaceIDs = Set(spaces.map(\.id))
        let indexWasLoaded = indexPruneSafe
        Task.detached(priority: .utility) {
            Self.pruneStagedCopies(in: pickDirectory)
            Self.pruneImportStaging()
            Self.prunePersistArtifacts(in: root)
            if indexWasLoaded {
                Self.pruneOrphanSpaceDirectories(
                    in: root, knownSpaceIDs: knownSpaceIDs
                )
            }
        }
        releaseMutationLock(loadToken)
    }

    /// Whether an index (main or backup) was actually decoded at
    /// launch. Orphan-directory pruning is only safe then: with a
    /// corrupt/missing index the in-memory space list is empty
    /// while the directories on disk are the only copy left.
    /// Orphan pruning is only safe when the *main* index decoded
    /// completely (right version, within cap, no duplicate ids):
    /// a backup-derived, truncated or duplicate-filtered list
    /// may omit recoverable spaces whose directories must not
    /// be deleted.
    private var indexPruneSafe = false

    /// Deletes `<root>/<UUID>` directories no loaded space claims:
    /// leftovers of a create/import that died between making the
    /// directory and persisting the index, or of a delete whose
    /// background removal was interrupted by termination. Only
    /// UUID-named directories are touched.
    private nonisolated static func pruneOrphanSpaceDirectories(
        in root: URL,
        knownSpaceIDs: Set<UUID>
    ) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else {
            return
        }
        // Age gate: this runs detached after launch, and a space
        // created in the meantime has a UUID the captured known
        // set cannot contain. Only directories untouched for an
        // hour are orphans; a fresh one is somebody's new space.
        // The gate is re-checked against the whole subtree
        // (space dir, files/, manifest) and against a fresh
        // read of the on-disk index immediately before removal:
        // checking only the space directory's mtime once, then
        // deleting later, raced a space created/imported into
        // after launch (imports touch files/, not the space
        // directory itself) and could delete a live space.
        let cutoff = Date().addingTimeInterval(-3600)
        for name in names {
            guard let id = UUID(uuidString: name),
                  !knownSpaceIDs.contains(id) else {
                continue
            }
            let url = root.appendingPathComponent(name)
            guard Self.directoryIsStale(url, cutoff: cutoff) else {
                continue
            }
            let identity = Self.fileIdentity(of: url)
            // Fresh index read: a space created after launch is
            // in the persisted index even though the captured
            // known set cannot contain it. If either index copy
            // mentions this id, it is not an orphan.
            if Self.indexOnDiskMentions(spaceID: id, in: root) {
                continue
            }
            // Re-validate right before deleting: same directory
            // (identity), still stale everywhere in its subtree.
            guard Self.fileIdentity(of: url) == identity,
                  identity != nil,
                  Self.directoryIsStale(url, cutoff: cutoff) else {
                continue
            }
            try? fm.removeItem(at: url)
            Self.syncDirectoryBestEffort(root)
        }
    }

    /// Stable identity of a file/directory (device + inode), so
    /// a prune can prove the item it is about to delete is the
    /// same one it stat-checked, not a fresh replacement at
    /// the same path.
    private nonisolated static func fileIdentity(
        of url: URL
    ) -> String? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        guard let device = (attributes?[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return nil }
        return "\(device):\(inode)"
    }

    /// Whether a space/staging directory shows no activity
    /// since `cutoff`: its own mtime, `files/` mtime and the
    /// manifest mtimes must all be old (or absent). A missing
    /// or unreadable timestamp counts as recent (keep it).
    private nonisolated static func directoryIsStale(
        _ url: URL, cutoff: Date
    ) -> Bool {
        let fm = FileManager.default
        let candidates = [
            url,
            url.appendingPathComponent("files", isDirectory: true),
            url.appendingPathComponent("manifest.json"),
            url.appendingPathComponent("manifest.json.bak")
        ]
        for candidate in candidates {
            guard fm.fileExists(atPath: candidate.path) else {
                continue
            }
            let modified = (try? fm.attributesOfItem(
                atPath: candidate.path
            ))?[.modificationDate] as? Date
            guard let modified, modified < cutoff else {
                return false
            }
        }
        return true
    }

    /// Whether the persisted index (main or backup) currently
    /// on disk lists `spaceID`. Bounded read; an unreadable
    /// index answers true (keep the directory) rather than
    /// risking deletion of the only copy.
    private nonisolated static func indexOnDiskMentions(
        spaceID: UUID, in root: URL
    ) -> Bool {
        let fm = FileManager.default
        let indexURL = root.appendingPathComponent("workspaces.json")
        for url in [indexURL, indexURL.appendingPathExtension("bak")] {
            guard fm.fileExists(atPath: url.path) else { continue }
            let size = (try? fm.attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber
            guard let size, size.intValue <= 16 * 1024 * 1024,
                  let data = try? Data(contentsOf: url),
                  data.count <= 16 * 1024 * 1024 else {
                return true
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let index = try? decoder.decode(
                SharedSpaceIndexFile.self, from: data
            ) else {
                // Undecodable index may still name this space;
                // a raw scan is the conservative answer.
                if String(decoding: data, as: UTF8.self)
                    .contains(spaceID.uuidString) {
                    return true
                }
                continue
            }
            if index.spaces.contains(where: { $0.id == spaceID }) {
                return true
            }
        }
        return false
    }

    /// Removes stale persist artifacts that otherwise never
    /// clear: `*.tmp-*` temp files left by a crash mid-write
    /// (older than a day; the serial writer cannot still be
    /// using one that old) and `*.corrupt-*` archives older
    /// than 30 days, keeping the newest archive per file for
    /// manual recovery. Runs at launch over the root (index
    /// artifacts) and each space directory (manifest ones).
    private nonisolated static func prunePersistArtifacts(
        in root: URL
    ) {
        let fm = FileManager.default
        var directories = [root]
        if let names = try? fm.contentsOfDirectory(atPath: root.path) {
            for name in names where UUID(uuidString: name) != nil {
                directories.append(
                    root.appendingPathComponent(name, isDirectory: true)
                )
            }
        }
        let tmpCutoff = Date().addingTimeInterval(-24 * 60 * 60)
        let corruptCutoff = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        for directory in directories {
            guard let names = try? fm.contentsOfDirectory(
                atPath: directory.path
            ) else { continue }
            var corruptByBase: [String: [(url: URL, modified: Date)]] = [:]
            for name in names {
                let url = directory.appendingPathComponent(name)
                let attributes = try? fm.attributesOfItem(
                    atPath: url.path
                )
                guard (attributes?[.type] as? FileAttributeType)
                        == .typeRegular,
                      let modified = attributes?[.modificationDate]
                        as? Date else { continue }
                if name.contains(".tmp-") {
                    if modified < tmpCutoff {
                        try? fm.removeItem(at: url)
                    }
                } else if let range = name.range(of: ".corrupt-") {
                    let base = String(name[..<range.lowerBound])
                    corruptByBase[base, default: []]
                        .append((url, modified))
                }
            }
            for archives in corruptByBase.values {
                let sorted = archives.sorted { $0.modified > $1.modified }
                for archive in sorted.dropFirst()
                where archive.modified < corruptCutoff {
                    try? fm.removeItem(at: archive.url)
                }
            }
        }
    }

    // MARK: Disk-space precheck

    /// Whether the volume holding `directory` has room for
    /// `bytes` more (plus headroom, so an import never fills the
    /// disk to zero). Unknown capacity (resource values
    /// unavailable) allows the operation: the copy itself still
    /// fails cleanly on ENOSPC, just later. Every path that can
    /// materialize hundreds of MB -- archive copy + extraction +
    /// commit copy peaks over 1.5GB at the caps -- checks this
    /// *before* writing, so the failure is an explicit
    /// insufficient-disk error instead of a half-written staging
    /// tree and a generic save failure.
    nonisolated static func hasAvailableSpace(
        forBytes bytes: Int64,
        at directory: URL
    ) -> Bool {
        guard bytes > 0 else { return true }
        let values = try? directory.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        let available = values?.volumeAvailableCapacityForImportantUsage
            ?? values?.volumeAvailableCapacity.map(Int64.init)
        guard let available else { return true }
        return available >= bytes + 16 * 1024 * 1024
    }

    // MARK: Loading

    // SharedSpaceIndexFile/SharedSpaceManifestFile are fileprivate top-level types
    // (below the store) so the background persist writer can
    // encode and validate them off the main actor.

    private nonisolated static func jsonDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Set when an index file (main or `.bak`) exists on disk but
    /// neither copy decodes. The space list is then *unknown*,
    /// not empty: persisting the empty in-memory list would
    /// overwrite the only record of every space (and orphan
    /// pruning would later delete their directories), so index
    /// persists are refused and the damaged files are preserved
    /// untouched for manual recovery, mirroring WorkflowStore.
    private var indexPersistenceBlocked = false

    /// Everything the background launch load decoded, applied
    /// to the store in one main-actor step.
    private struct LoadSnapshot: Sendable {
        var spaces: [SharedSpace] = []
        var entriesBySpace: [UUID: [SharedFileEntry]] = [:]
        var degradedSpaceIDs: Set<UUID> = []
        var recoveredSpaceIDs: Set<UUID> = []
        var isEnabled = true
        var indexPersistenceBlocked = false
        var indexPruneSafe = false
        var indexRecoveredFromBackup = false
        var saveError: String?
    }

    /// Reads the index and every manifest off the main actor.
    /// A main file that is missing, undecodable, or merely
    /// *incomplete* (truncated/duplicate/over-cap, entries
    /// whose files are missing or size-mismatched) falls back
    /// to a complete `.bak` when one exists, marked recovered
    /// so the rollback is bannered and repaired -- never
    /// silent. Only when neither copy is complete does the
    /// space degrade / the index block, preserving both
    /// damaged files untouched.
    private nonisolated static func loadSnapshot(
        root: URL
    ) -> LoadSnapshot {
        let fm = FileManager.default
        var snapshot = LoadSnapshot()
        let indexURL = root.appendingPathComponent("workspaces.json")
        let backupIndexURL = indexURL.appendingPathExtension("bak")
        func indexIsComplete(_ index: SharedSpaceIndexFile) -> Bool {
            index.version == 1
                && index.spaces.count <= maxSpaces
                && Set(index.spaces.map(\.id)).count
                    == index.spaces.count
                && index.spaces.allSatisfy {
                    $0.boundAccounts.count <= 50
                        && Set($0.boundAccounts.map(\.id)).count
                            == $0.boundAccounts.count
                        && !$0.name.isEmpty && $0.name.count <= 32
                }
        }
        let mainIndex = readJSON(
            SharedSpaceIndexFile.self, from: indexURL
        )
        let backupIndex = readJSON(
            SharedSpaceIndexFile.self, from: backupIndexURL
        )
        let index: SharedSpaceIndexFile?
        if let mainIndex, indexIsComplete(mainIndex) {
            index = mainIndex
            snapshot.indexPruneSafe = true
        } else if let backupIndex, indexIsComplete(backupIndex) {
            index = backupIndex
            snapshot.indexRecoveredFromBackup = true
        } else if let mainIndex {
            index = mainIndex
            snapshot.indexPersistenceBlocked = true
            snapshot.saveError = "save_failed"
        } else if let backupIndex {
            index = backupIndex
            snapshot.indexRecoveredFromBackup = true
            snapshot.indexPersistenceBlocked = true
            snapshot.saveError = "save_failed"
        } else {
            index = nil
            if fm.fileExists(atPath: indexURL.path)
                || fm.fileExists(atPath: backupIndexURL.path) {
                snapshot.indexPersistenceBlocked = true
                snapshot.saveError = "save_failed"
            }
        }
        guard let index else { return snapshot }
        snapshot.isEnabled = index.enabled
        var seenSpaceIDs = Set<UUID>()
        snapshot.spaces = Array(index.spaces.prefix(maxSpaces))
            .filter { seenSpaceIDs.insert($0.id).inserted }
            .map { space in
                var space = space
                var seenBound = Set<UUID>()
                space.boundAccounts = Array(
                    space.boundAccounts
                        .filter { seenBound.insert($0.id).inserted }
                        .prefix(50)
                )
                return space
            }
        for space in snapshot.spaces {
            let spaceDir = root.appendingPathComponent(
                space.id.uuidString, isDirectory: true
            )
            let manifestURL = spaceDir
                .appendingPathComponent("manifest.json")
            let filesDir = spaceDir
                .appendingPathComponent("files", isDirectory: true)
            func readManifest(
                _ url: URL
            ) -> SharedSpaceManifestFile? {
                guard let manifest = readJSON(
                    SharedSpaceManifestFile.self, from: url
                ), manifest.version == 1,
                   manifest.spaceID == space.id else {
                    return nil
                }
                return manifest
            }
            // Valid entries plus whether the manifest is
            // complete: every entry valid, within cap, and
            // its file present at exactly the recorded size.
            // Entries used to be trusted without ever checking
            // the bytes exist, so a missing/truncated file
            // listed as healthy until feed/export failed.
            func evaluate(
                _ manifest: SharedSpaceManifestFile
            ) -> (entries: [SharedFileEntry], complete: Bool) {
                var seenEntryIDs = Set<UUID>()
                var seenStoredNames = Set<String>()
                var complete = manifest.entries.count
                    <= maxEntriesPerSpace
                var valid: [SharedFileEntry] = []
                for entry in manifest.entries {
                    guard entry.size >= 0,
                          entry.size <= maxFileSize,
                          !entry.fileName.isEmpty,
                          entry.fileName.count <= 255,
                          entry.storedFileName
                            == (entry.storedFileName as NSString)
                                .lastPathComponent,
                          !entry.storedFileName.contains("/"),
                          !entry.storedFileName.contains("\\"),
                          entry.summary.count <= 500,
                          entry.mimeType.count <= 128,
                          (entry.sourceAccountName?.count ?? 0) <= 64,
                          seenEntryIDs.insert(entry.id).inserted,
                          seenStoredNames.insert(
                              entry.storedFileName.lowercased()
                          ).inserted else {
                        complete = false
                        continue
                    }
                    let fileURL = filesDir.appendingPathComponent(
                        entry.storedFileName
                    )
                    let attributes = try? fm.attributesOfItem(
                        atPath: fileURL.path
                    )
                    let actualSize = (attributes?[.size] as? NSNumber)?
                        .int64Value
                    if (attributes?[.type] as? FileAttributeType)
                            != .typeRegular
                        || actualSize != entry.size {
                        complete = false
                    }
                    valid.append(entry)
                }
                return (
                    Array(valid.prefix(maxEntriesPerSpace)),
                    complete && valid.count == manifest.entries.count
                )
            }
            let mainManifest = readManifest(manifestURL)
            let backupManifest = readManifest(
                manifestURL.appendingPathExtension("bak")
            )
            let mainEval = mainManifest.map(evaluate)
            let backupEval = backupManifest.map(evaluate)
            if let mainEval, mainEval.complete {
                snapshot.entriesBySpace[space.id] = mainEval.entries
            } else if let backupEval, backupEval.complete {
                snapshot.entriesBySpace[space.id] = backupEval.entries
                snapshot.recoveredSpaceIDs.insert(space.id)
            } else if let mainEval {
                snapshot.entriesBySpace[space.id] = mainEval.entries
                snapshot.degradedSpaceIDs.insert(space.id)
            } else if let backupEval {
                snapshot.entriesBySpace[space.id] = backupEval.entries
                snapshot.degradedSpaceIDs.insert(space.id)
                snapshot.recoveredSpaceIDs.insert(space.id)
            } else {
                snapshot.entriesBySpace[space.id] = []
                if fm.fileExists(atPath: manifestURL.path)
                    || fm.fileExists(
                        atPath: manifestURL
                            .appendingPathExtension("bak").path
                    ) {
                    snapshot.degradedSpaceIDs.insert(space.id)
                }
            }
        }
        if snapshot.indexRecoveredFromBackup
            || !snapshot.recoveredSpaceIDs.isEmpty,
           snapshot.saveError == nil {
            snapshot.saveError = "共享空间数据已从备份恢复，请核对文件列表。 / Shared-space data was recovered from backup; please check the file list."
        }
        return snapshot
    }

    private nonisolated static func readJSON<T: Decodable>(
        _ type: T.Type, from url: URL
    ) -> T? {
        let fm = FileManager.default
        let attributes = try? fm.attributesOfItem(atPath: url.path)
        if let size = attributes?[.size] as? NSNumber,
           size.intValue > 16 * 1024 * 1024 {
            return nil
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= 16 * 1024 * 1024 else {
            return nil
        }
        return try? jsonDecoder().decode(type, from: data)
    }

    // MARK: Background persistence
    //
    // Encoding, current-file validation, .bak rotation and both
    // fsyncs used to run synchronously on the main actor at
    // every mutation (rename/delete/import batch): a manifest
    // persist could read+decode up to 16MB, copy a corrupt file
    // aside, and fsync twice while blocking the UI. Now every
    // persist captures a Sendable snapshot on the main actor and
    // submits it synchronously -- before any suspension point --
    // to a serial background writer, then awaits its outcome:
    //
    // - Submission order is exactly main-actor mutation order,
    //   and the writer is FIFO with no coalescing, so a later
    //   index write (e.g. a space deletion) can never land
    //   before an earlier manifest write it must follow, and a
    //   checked caller only reports success once its snapshot
    //   is durably on disk.
    // - A caller whose space was deleted while its persist was
    //   queued must re-validate after the await (see
    //   `persistImportedEntries`): the bytes landing does not
    //   make the import a success once the space is gone.
    // - `persistManifest` refuses to write for a space that no
    //   longer exists (or whose entries are missing) instead of
    //   recreating its directory with an empty manifest -- that
    //   resurrection is what made delete-during-import report
    //   a false success.

    private let persistWriter = SharedSpacePersistWriter()
    /// Bumped on every index-persist submission so a failed
    /// fire-and-forget write (`setEnabled`) only rolls back when
    /// no newer index snapshot has superseded it.
    private var indexPersistGeneration = 0

    // MARK: Mutation transaction lock
    //
    // Import batches append entries in memory before the batch
    // manifest persist lands. Without isolation a concurrent
    // export/feed could ship uncommitted entries, a second
    // batch's manifest could persist the first batch's entries
    // (which then resurrect after the first batch rolls back),
    // and a rename/delete rollback could clobber a manifest a
    // concurrent import already landed. Every mutating
    // operation -- and feed/export snapshot+build -- therefore
    // runs under one FIFO async lock. Nested paths call the *Impl functions directly instead
    // of re-entering (no @TaskLocal: see CredentialService
    // 1.5.5(22) swift_task_dealloc crash).
    private var mutationLockOwner: UUID?
    /// FIFO ticket queue (tokens only, no continuations):
    /// waiters poll for their turn, see acquireMutationLock.
    private var mutationLockQueue: [UUID] = []
    private var pendingEnabledChange: Bool?
    private var indexRepairPending = false

    // Deliberately concrete (no generic/rethrows/@TaskLocal,
    // no optimize-none band-aid): 1.5.5(22) crash log
    // FD74313F shows swift_task_dealloc ->
    // swift_Concurrency_fatalError in a generic lock
    // specialization on iOS 17.1.2 when built with Xcode 26.4
    // (task-allocator LIFO violation); a generic mutation
    // lock is the same hazard class. Callers acquire a UUID
    // token, run their Impl, and release explicitly exactly
    // once.
    //
    // P2-2: waiting is a 10ms poll on a FIFO ticket queue
    // (the CredentialService polling shape), with no waiter
    // continuations, no cancellation handler and no
    // onCancel Task. Ticket order preserves the old FIFO
    // wake-up order; a waiter cancelled while queued removes
    // its own ticket and never takes the lock.
    private func acquireMutationLock() async -> UUID? {
        // Idle fast path must honour cancellation too: a task
        // cancelled before it even queued must not take the
        // lock and run a heavy operation (up to 512MB).
        if Task.isCancelled { return nil }
        let token = UUID()
        if mutationLockOwner == nil, mutationLockQueue.isEmpty {
            mutationLockOwner = token
            return token
        }
        mutationLockQueue.append(token)
        while true {
            if Task.isCancelled {
                mutationLockQueue.removeAll { $0 == token }
                // Last waiter gone with the lock free: nobody
                // will release it, so flush any deferred index
                // change here instead of stranding it.
                if mutationLockOwner == nil,
                   mutationLockQueue.isEmpty {
                    flushDeferredIndexChanges()
                }
                return nil
            }
            if mutationLockOwner == nil,
               mutationLockQueue.first == token {
                mutationLockQueue.removeFirst()
                mutationLockOwner = token
                // Cancelled in the same instant the lock freed
                // up: hand it straight on (release runs any
                // deferred index change first) without running
                // the operation.
                if Task.isCancelled {
                    releaseMutationLock(token)
                    return nil
                }
                return token
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func releaseMutationLock(_ token: UUID) {
        guard mutationLockOwner == token else { return }
        // Deferred index changes submit before the next waiter
        // mutates, so FIFO writer order matches state order.
        // They run synchronously here on the main actor, and
        // the head waiter can only observe the freed lock on
        // its next poll after this function returns, so the
        // ordering guarantee is unchanged.
        flushDeferredIndexChanges()
        mutationLockOwner = nil
    }

    private func flushDeferredIndexChanges() {
        if let pendingEnabledChange {
            self.pendingEnabledChange = nil
            applyEnabledChange(pendingEnabledChange)
        }
        if indexRepairPending {
            indexRepairPending = false
            submitIndexRepair()
        }
    }

    /// Fire-and-forget index persist of the current state, used
    /// to repair a superseded failed index write after the
    /// mutation that superseded it has rolled back.
    private func submitIndexRepair() {
        guard !indexPersistenceBlocked else { return }
        indexPersistGeneration += 1
        persistWriter.submit(
            payload: .index(SharedSpaceIndexFile(
                version: 1, enabled: isEnabled, spaces: spaces
            )),
            to: indexFileURL
        ) { [weak self] landed in
            guard !landed else { return }
            Task { @MainActor [weak self] in
                self?.saveError = "save_failed"
            }
        }
    }

    /// P2-3 completion plumbing for the two checked persists
    /// below: no checked continuation anywhere on this
    /// path. The writer already had a completion API
    /// (`SharedSpacePersistWriter.submit`); the store now
    /// exposes completion cores too, and the async wrappers
    /// the existing callers use poll a result box every 10ms
    /// instead of suspending on a continuation. Submission
    /// still happens synchronously, in main-actor order,
    /// before the wrapper first suspends.
    private final class PersistCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func markCancelled() {
            lock.lock(); cancelled = true; lock.unlock()
        }
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
    }

    private final class PersistResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func store(_ result: Bool) {
            lock.lock(); value = result; lock.unlock()
        }
        func poll() -> Bool? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    /// Persists the index snapshot. Cancellation is honoured
    /// only before submission: once the job is queued on the
    /// serial writer it cannot be recalled, so a cancellation
    /// arriving while queued does not turn a landed write into
    /// a reported failure (callers roll back on false, which
    /// would desync memory from the landed disk state). It
    /// only suppresses the `saveError` banner, via the flag
    /// the async wrapper marks when its task is cancelled.
    /// `force` is for rollback paths (deleting a half-built
    /// import space) that must land even though the caller's
    /// task was cancelled. Completion runs on the main actor.
    private func persistIndex(
        force: Bool = false,
        cancelFlag: PersistCancelFlag,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        if !force, cancelFlag.isCancelled {
            completion(false)
            return
        }
        guard !indexPersistenceBlocked else {
            if !cancelFlag.isCancelled { saveError = "save_failed" }
            completion(false)
            return
        }
        let payload = SharedSpacePersistPayload.index(
            SharedSpaceIndexFile(version: 1, enabled: isEnabled, spaces: spaces)
        )
        let url = indexFileURL
        indexPersistGeneration += 1
        let generation = indexPersistGeneration
        persistWriter.submit(payload: payload, to: url) { [weak self] landed in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion(landed)
                    return
                }
                if !landed {
                    if !cancelFlag.isCancelled {
                        self.saveError = "save_failed"
                    }
                    if generation != self.indexPersistGeneration {
                        // A newer index snapshot superseded this
                        // failed write; if that one also fails
                        // and rolls back, the current state
                        // still needs a repair write once the
                        // mutation lock releases.
                        self.indexRepairPending = true
                    }
                }
                completion(landed)
            }
        }
    }

    @discardableResult
    private func persistIndex(force: Bool = false) async -> Bool {
        let cancelFlag = PersistCancelFlag()
        if Task.isCancelled { cancelFlag.markCancelled() }
        let box = PersistResultBox()
        // Synchronous submission (see above): enqueued in
        // main-actor order before this function first suspends.
        persistIndex(force: force, cancelFlag: cancelFlag) { landed in
            box.store(landed)
        }
        while true {
            if let ok = box.poll() { return ok }
            if Task.isCancelled { cancelFlag.markCancelled() }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// `allowDegradedRepair` is only for the explicit repair
    /// flow, which has already salvaged a replacement entry
    /// list; ordinary mutations stay refused while degraded.
    /// `force` mirrors `persistIndex(force:)` for rollbacks.
    /// Completion runs on the main actor.
    private func persistManifest(
        spaceID: UUID,
        allowDegradedRepair: Bool = false,
        force: Bool = false,
        cancelFlag: PersistCancelFlag,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        if !force, cancelFlag.isCancelled {
            completion(false)
            return
        }
        // Never resurrect a deleted space: a missing space (or
        // missing entry list) is a failed persist, not an empty
        // manifest written into a recreated directory.
        // A degraded space's in-memory list is a filtered subset
        // (or empty) of the on-disk manifest: writing it back
        // would permanently drop the omitted entries' index,
        // and the rotation would then overwrite the last backup
        // that still named them. Ordinary mutations are refused
        // until the manifest is recovered; the damaged files
        // stay untouched on disk. (Deleting the whole space is
        // the explicit exception: it writes only the index.)
        guard allowDegradedRepair
                || !degradedSpaceIDs.contains(spaceID) else {
            saveError = "space_degraded_note"
            completion(false)
            return
        }
        guard space(id: spaceID) != nil,
              let entries = entriesBySpace[spaceID] else {
            if !cancelFlag.isCancelled { saveError = "save_failed" }
            completion(false)
            return
        }
        let payload = SharedSpacePersistPayload.manifest(
            SharedSpaceManifestFile(
                version: 1,
                spaceID: spaceID,
                entries: entries
            )
        )
        let url = manifestFileURL(spaceID)
        persistWriter.submit(payload: payload, to: url) { [weak self] landed in
            Task { @MainActor [weak self] in
                if !landed, !cancelFlag.isCancelled {
                    self?.saveError = "save_failed"
                }
                completion(landed)
            }
        }
    }

    @discardableResult
    private func persistManifest(
        spaceID: UUID,
        allowDegradedRepair: Bool = false,
        force: Bool = false
    ) async -> Bool {
        let cancelFlag = PersistCancelFlag()
        if Task.isCancelled { cancelFlag.markCancelled() }
        let box = PersistResultBox()
        persistManifest(
            spaceID: spaceID,
            allowDegradedRepair: allowDegradedRepair,
            force: force,
            cancelFlag: cancelFlag
        ) { landed in
            box.store(landed)
        }
        while true {
            if let ok = box.poll() { return ok }
            if Task.isCancelled { cancelFlag.markCancelled() }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func setEnabled(_ enabled: Bool) {
        // While a mutation transaction holds the lock (or a
        // waiter is queued for it and will mutate next), an
        // index snapshot taken now would capture its
        // optimistic state and could resurrect it after
        // rollback. Defer to lock release, where the snapshot
        // is taken in FIFO order.
        if mutationLockOwner != nil || !mutationLockQueue.isEmpty {
            pendingEnabledChange = enabled
            return
        }
        applyEnabledChange(enabled)
    }

    private func applyEnabledChange(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        guard !indexPersistenceBlocked else {
            saveError = "save_failed"
            return
        }
        isEnabled = enabled
        indexPersistGeneration += 1
        let generation = indexPersistGeneration
        persistWriter.submit(
            payload: .index(
                SharedSpaceIndexFile(
                    version: 1, enabled: isEnabled, spaces: spaces
                )
            ),
            to: indexFileURL
        ) { [weak self] landed in
            guard !landed else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.saveError = "save_failed"
                if generation == self.indexPersistGeneration,
                   self.isEnabled == enabled {
                    self.isEnabled = !enabled
                } else if generation != self.indexPersistGeneration {
                    // Superseded by a mutation snapshot that may
                    // itself fail and roll back, leaving this
                    // enabled value optimistic-only. Repair the
                    // index once the lock releases (or now).
                    if self.mutationLockOwner == nil,
                       self.mutationLockQueue.isEmpty {
                        self.submitIndexRepair()
                    } else {
                        self.indexRepairPending = true
                    }
                }
            }
        }
    }

    // MARK: Space management

    func space(id: UUID) -> SharedSpace? {
        spaces.first { $0.id == id }
    }

    /// Newest-first cache validated by full equality with the
    /// stored array (cheap next to a sort, and exact: renames or
    /// deletions miss and re-sort). entries(for:) is called
    /// several times per body pass.
    private var sortedEntriesCache: [UUID: (source: [SharedFileEntry], sorted: [SharedFileEntry])] = [:]

    func entries(for spaceID: UUID) -> [SharedFileEntry] {
        let entries = entriesBySpace[spaceID] ?? []
        if let cached = sortedEntriesCache[spaceID], cached.source == entries {
            return cached.sorted
        }
        let sorted = entries.sorted { $0.createdAt > $1.createdAt }
        sortedEntriesCache[spaceID] = (source: entries, sorted: sorted)
        return sorted
    }

    func totalSize(for spaceID: UUID) -> Int64 {
        (entriesBySpace[spaceID] ?? []).reduce(0) { $0 + $1.size }
    }

    /// Creates a space with a locked binding. At least one bound
    /// account is required and the caller must have selected them
    /// explicitly (the UI preselects nobody).
    @discardableResult
    func createSpace(
        name: String,
        colorHex: String,
        boundAccounts: [SharedSpace.BoundAccount]
    ) async -> SharedSpace? {
        switch await createSpaceOutcome(
            name: name, colorHex: colorHex,
            boundAccounts: boundAccounts
        ) {
        case .created(let space): return space
        case .cancelled, .failed: return nil
        }
    }

    func createSpaceOutcome(
        name: String,
        colorHex: String,
        boundAccounts: [SharedSpace.BoundAccount]
    ) async -> CreateSpaceOutcome {
        guard let token = await acquireMutationLock() else {
            return .cancelled
        }
        let result = await createSpaceImpl(
            name: name, colorHex: colorHex,
            boundAccounts: boundAccounts
        )
        releaseMutationLock(token)
        return result
    }

    private func createSpaceImpl(
        name: String,
        colorHex: String,
        boundAccounts: [SharedSpace.BoundAccount]
    ) async -> CreateSpaceOutcome {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32,
              !boundAccounts.isEmpty, boundAccounts.count <= 50,
              spaces.count < Self.maxSpaces,
              !indexPersistenceBlocked else {
            if indexPersistenceBlocked, !Task.isCancelled {
                saveError = "save_failed"
            }
            return Task.isCancelled ? .cancelled : .failed
        }
        var seen = Set<UUID>()
        let bound = boundAccounts.filter { seen.insert($0.id).inserted }
        let space = SharedSpace(
            id: UUID(),
            name: String(trimmed.prefix(32)),
            colorHex: colorHex,
            createdAt: Date(),
            boundAccounts: bound
        )
        // Directory creation off the main actor, before the
        // space becomes visible: a visible space with no
        // directory yet could be deleted (or imported into)
        // against a half-created tree.
        let filesDir = filesDirectory(space.id)
        let spaceDir = spaceDirectory(space.id)
        let rootDir = rootDirectory
        let created = await Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.createDirectory(
                    at: filesDir,
                    withIntermediateDirectories: true
                )
                // Fsync each new directory entry (files/ in the
                // space dir, space dir in the root, root in its
                // parent) so a crash cannot keep the index
                // entry for a space whose directory vanished.
                try SharedSpaceStore.syncDirectoryThrowing(filesDir)
                try SharedSpaceStore.syncDirectoryThrowing(spaceDir)
                try SharedSpaceStore.syncDirectoryThrowing(rootDir)
                return true
            } catch {
                return false
            }
        }.value
        guard created else {
            if !Task.isCancelled { saveError = "save_failed" }
            let directory = spaceDirectory(space.id)
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: directory)
            }
            return Task.isCancelled ? .cancelled : .failed
        }
        // Cancelled (or cap reached) while creation ran: the
        // space never became visible, so removing its fresh
        // directory is a clean abort, not a save failure.
        guard !Task.isCancelled, spaces.count < Self.maxSpaces else {
            if !Task.isCancelled { saveError = "save_failed" }
            let directory = spaceDirectory(space.id)
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: directory)
            }
            return Task.isCancelled ? .cancelled : .failed
        }
        spaces.append(space)
        entriesBySpace[space.id] = []
        // Manifest first, index second. The index is what makes
        // the space exist after a relaunch, so it must land last:
        // the old order (index, then manifest) left a ghost space
        // in the persisted index when the manifest write failed --
        // memory rolled back, but the next launch resurrected an
        // empty space the user never successfully created. With
        // this order a failure at either step leaves at most an
        // orphan directory, which launch pruning removes. The
        // writer is FIFO, so the index job submitted second
        // also lands second. A space deleted while these
        // persists were queued is a failed creation, not a
        // success: the deletion's index job was submitted after
        // ours and wins on disk, and memory no longer has it.
        let manifestLanded = await persistManifest(spaceID: space.id)
        let persistedIndex = await persistIndex(); let indexLanded = manifestLanded && persistedIndex
        guard indexLanded, self.space(id: space.id) != nil else {
            spaces.removeAll { $0.id == space.id }
            entriesBySpace.removeValue(forKey: space.id)
            sortedEntriesCache.removeValue(forKey: space.id)
            persistWriter.forget(manifestFileURL(space.id))
            if !Task.isCancelled { saveError = "save_failed" }
            let directory = spaceDirectory(space.id)
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: directory)
            }
            // Cancellation before the index job was submitted
            // aborted the creation; it is not a save failure.
            // (Cancellation after submission cannot recall the
            // job, and a landed index returns .created above.)
            return Task.isCancelled && !indexLanded
                ? .cancelled : .failed
        }
        return .created(space)
    }

    /// Renames a space. The binding itself can never be edited.
    @discardableResult
    func renameSpace(id: UUID, name: String) async -> Bool {
        await renameSpaceOutcome(id: id, name: name) == .success
    }

    func renameSpaceOutcome(
        id: UUID, name: String
    ) async -> MutationOutcome {
        guard let token = await acquireMutationLock() else {
            return .cancelled
        }
        let result = await renameSpaceImpl(id: id, name: name)
        releaseMutationLock(token)
        return result
    }

    private func renameSpaceImpl(
        id: UUID, name: String
    ) async -> MutationOutcome {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32,
              let index = spaces.firstIndex(where: { $0.id == id }) else {
            return Task.isCancelled ? .cancelled : .failed
        }
        let old = spaces[index].name
        let newName = String(trimmed.prefix(32))
        spaces[index].name = newName
        if await persistIndex() {
            // Deleted while the persist was queued: the rename
            // landed in an index snapshot the deletion's later
            // snapshot supersedes, so it is not a success.
            return space(id: id)?.name == newName
                ? .success : .failed
        }
        // Roll back only our own change: a newer rename (or a
        // deletion) that landed meanwhile must not be clobbered.
        if let current = spaces.firstIndex(where: { $0.id == id }),
           spaces[current].name == newName {
            spaces[current].name = old
        }
        return Task.isCancelled ? .cancelled : .failed
    }

    /// Deletes a space, its manifest and all of its files. This is the
    /// only way to dissolve a binding. Returns false (and keeps
    /// the space) when the index persist fails, so callers never
    /// report a deletion that a relaunch would resurrect.
    @discardableResult
    func deleteSpace(id: UUID) async -> Bool {
        await deleteSpaceOutcome(id: id) == .success
    }

    func deleteSpaceOutcome(id: UUID) async -> MutationOutcome {
        guard let token = await acquireMutationLock() else {
            return .cancelled
        }
        let result = await deleteSpaceImpl(id: id)
        releaseMutationLock(token)
        return result
    }

    /// `force` is the rollback path (half-built import space):
    /// it must delete even when the caller's task was
    /// cancelled, so cancellation is not honoured there.
    @discardableResult
    private func deleteSpaceImpl(
        id: UUID, force: Bool = false
    ) async -> MutationOutcome {
        guard let index = spaces.firstIndex(where: { $0.id == id }) else {
            // Already gone: deleting again must not persist an
            // index snapshot (which could overwrite a newer
            // state) or recreate anything.
            return Task.isCancelled && !force
                ? .cancelled : .failed
        }
        let removedSpace = spaces[index]
        let oldEntries = entriesBySpace[id]
        let wasDegraded = degradedSpaceIDs.contains(id)
        spaces.removeAll { $0.id == id }
        entriesBySpace.removeValue(forKey: id)
        degradedSpaceIDs.remove(id)
        // Only delete files after the index persist lands;
        // otherwise a restart would resurrect the space
        // pointing at deleted files. Roll back on failure. The
        // FIFO writer guarantees every manifest job submitted
        // before this deletion (e.g. an in-flight import's) has
        // already landed when this index job completes, so the
        // directory removal below cannot race a queued manifest
        // write recreating the directory; manifests submitted
        // after the deletion are refused by `persistManifest`.
        guard await persistIndex(force: force) else {
            if space(id: id) == nil {
                spaces.insert(
                    removedSpace, at: min(index, spaces.count)
                )
                entriesBySpace[id] = oldEntries
                if wasDegraded { degradedSpaceIDs.insert(id) }
            }
            return Task.isCancelled && !force
                ? .cancelled : .failed
        }
        sortedEntriesCache.removeValue(forKey: id)
        persistWriter.forget(manifestFileURL(id))
        // Removing up to 512MB of files synchronously froze the
        // UI on the main actor. The index no longer references
        // the directory, so removal can finish in the background;
        // if the app dies first, launch pruning of orphan space
        // directories finishes the job.
        let directory = spaceDirectory(id)
        let rootDir = rootDirectory
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: directory)
            SharedSpaceStore.syncDirectoryBestEffort(rootDir)
        }
        return .success
    }

    // MARK: Binding validation

    /// Feed/write gate: the acting account must be in the locked
    /// binding set. Checked again at feed time, not just in the UI.
    func canUse(spaceID: UUID, accountID: UUID) -> Bool {
        space(id: spaceID)?.isBound(accountID: accountID) ?? false
    }

    /// The one lock decision every gate derives from, so the UI and
    /// the data layer can never disagree about whether a space is
    /// locked. `canUse` remains the authority for `usable`;
    /// `liveAccountIDs` (accounts that still exist) only separates
    /// `locked` — a bound account exists but is not acting, files
    /// stay hidden and export/rename/delete are refused — from
    /// `orphaned`, where every bound account was deleted and the
    /// space is read-only recovery (preview/share/export/delete,
    /// no feeding).
    enum SharedSpaceAccess: Equatable {
        case usable
        case locked
        case orphaned
        case missing
    }

    func accessLevel(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: Set<UUID>
    ) -> SharedSpaceAccess {
        guard let space = space(id: spaceID) else { return .missing }
        if let actingAccountID,
           canUse(spaceID: spaceID, accountID: actingAccountID) {
            return .usable
        }
        let anyBoundAlive = space.boundAccounts.contains {
            liveAccountIDs.contains($0.id)
        }
        return anyBoundAlive ? .locked : .orphaned
    }

    /// Bound accounts that still exist, in binding order.
    func liveBoundAccounts(
        spaceID: UUID,
        accounts: [Account]
    ) -> [Account] {
        guard let space = space(id: spaceID) else { return [] }
        return space.boundAccounts.compactMap { bound in
            accounts.first { $0.id == bound.id }
        }
    }

    // MARK: Importing files

    enum ImportError: Error, Equatable, Sendable {
        case cancelled
        case notBound
        case tooLarge
        case spaceFull
        case unreadable
        case saveFailed
        case insufficientDisk
    }

    /// Copies picked files into the space. `actingAccountID` is the
    /// account the user is operating as and must be bound. Copies run
    /// off the main actor with progress; security-scoped access is
    /// held for the whole copy and always released.
    ///
    /// The manifest is persisted once for the whole batch (after
    /// the last file, or after the last landed file on a partial
    /// failure), not once per file. Entries are appended in memory as they
    /// land; if the single batch persist fails, the whole batch
    /// is rolled back (entries and files) so memory never claims
    /// files the on-disk manifest does not have. Trade-off: a
    /// crash mid-batch leaves copied bytes orphaned on disk with
    /// the previous manifest intact, instead of a half-imported
    /// manifest; the space itself stays consistent either way.
    func importFiles(
        spaceID: UUID,
        urls: [URL],
        actingAccount: Account?
    ) async -> Result<Int, ImportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await importFilesImpl(
            spaceID: spaceID, urls: urls,
            actingAccount: actingAccount
        )
        releaseMutationLock(token)
        return result
    }

    private func importFilesImpl(
        spaceID: UUID,
        urls: [URL],
        actingAccount: Account?
    ) async -> Result<Int, ImportError> {
        guard let actingAccount, canUse(spaceID: spaceID, accountID: actingAccount.id) else {
            return .failure(.notBound)
        }
        guard urls.count <= Self.maxEntriesPerSpace else {
            return .failure(.spaceFull)
        }
        var importedEntries: [SharedFileEntry] = []
        importedEntries.reserveCapacity(urls.count)
        for url in urls {
            // Execution-time cancellation (page gone / cancel
            // button), not only while waiting for the lock:
            // stop before the next file and roll the whole
            // uncommitted batch back, so a cancelled batch
            // imports nothing instead of silently finishing.
            if Task.isCancelled {
                await rollbackImportedEntries(
                    importedEntries, spaceID: spaceID
                )
                return .failure(.cancelled)
            }
            guard canUse(spaceID: spaceID, accountID: actingAccount.id) else {
                if importedEntries.isEmpty { return .failure(.notBound) }
                guard await persistImportedEntries(
                    importedEntries, spaceID: spaceID,
                    actingAccountID: actingAccount.id
                ) else {
                    return .failure(
                        Task.isCancelled ? .cancelled : .saveFailed
                    )
                }
                return .success(importedEntries.count)
            }
            let result = await importOneFile(
                spaceID: spaceID,
                sourceURL: url,
                displayName: url.lastPathComponent,
                sourceAccount: actingAccount,
                persistManifestAfter: false
            )
            switch result {
            case .success(let entry):
                importedEntries.append(entry)
            case .failure(let error):
                if error == .cancelled || Task.isCancelled {
                    await rollbackImportedEntries(
                        importedEntries, spaceID: spaceID
                    )
                    return .failure(.cancelled)
                }
                if importedEntries.isEmpty { return .failure(error) }
                // Partial success: keep what landed, report the count.
                guard await persistImportedEntries(
                    importedEntries, spaceID: spaceID,
                    actingAccountID: actingAccount.id
                ) else {
                    return .failure(
                        Task.isCancelled ? .cancelled : .saveFailed
                    )
                }
                return .success(importedEntries.count)
            }
        }
        if Task.isCancelled {
            await rollbackImportedEntries(
                importedEntries, spaceID: spaceID
            )
            return .failure(.cancelled)
        }
        guard await persistImportedEntries(
            importedEntries, spaceID: spaceID,
            actingAccountID: actingAccount.id
        ) else {
            return .failure(
                Task.isCancelled ? .cancelled : .saveFailed
            )
        }
        return .success(importedEntries.count)
    }

    /// Persists the manifest once for a batch of entries that were
    /// appended with `persistManifestAfter: false`. On failure the
    /// batch is rolled back so in-memory entries and the on-disk
    /// manifest stay in agreement. Degraded spaces never reach
    /// here: their manifest must not be overwritten (see
    /// `persistManifest`).
    private func persistImportedEntries(
        _ entries: [SharedFileEntry],
        spaceID: UUID,
        actingAccountID: UUID? = nil
    ) async -> Bool {
        // Binding rechecked at commit time, not only at batch
        // start: a binding/space change during the copies must
        // not land entries under a stale authorization.
        if let actingAccountID,
           !canUse(spaceID: spaceID, accountID: actingAccountID) {
            await rollbackImportedEntries(entries, spaceID: spaceID)
            return false
        }
        guard !entries.isEmpty else {
            // Nothing to persist is only a success if the space
            // the batch targeted still exists and the batch was
            // not cancelled.
            return !Task.isCancelled && space(id: spaceID) != nil
        }
        // The space may have been deleted between files of the
        // batch (entries appended in memory, manifest not yet
        // persisted): persisting then would recreate its
        // directory with an empty manifest and report the batch
        // as imported into a space that no longer exists.
        guard batchStillPresent(entries, spaceID: spaceID) else {
            await rollbackImportedEntries(entries, spaceID: spaceID)
            return false
        }
        guard await persistManifest(spaceID: spaceID) else {
            await rollbackImportedEntries(entries, spaceID: spaceID)
            return false
        }
        // Deleted while the persist was queued: the manifest
        // bytes landed, but the deletion's index write (queued
        // after it) and directory removal win, so the batch did
        // not import anywhere. Roll back and fail, never report
        // a partial/full success for a deleted space.
        guard batchStillPresent(entries, spaceID: spaceID),
              actingAccountID.map({
                  canUse(spaceID: spaceID, accountID: $0)
              }) ?? true else {
            await rollbackImportedEntries(entries, spaceID: spaceID)
            return false
        }
        return true
    }

    /// Whether the space still exists and still holds every
    /// entry of an in-flight batch.
    private func batchStillPresent(
        _ entries: [SharedFileEntry],
        spaceID: UUID
    ) -> Bool {
        guard space(id: spaceID) != nil,
              let current = entriesBySpace[spaceID] else {
            return false
        }
        let currentIDs = Set(current.map(\.id))
        return entries.allSatisfy { currentIDs.contains($0.id) }
    }

    /// Removes batch entries (memory first, then their files off
    /// the main actor) after a failed manifest persist.
    private func rollbackImportedEntries(
        _ entries: [SharedFileEntry],
        spaceID: UUID
    ) async {
        let ids = Set(entries.map(\.id))
        entriesBySpace[spaceID]?.removeAll { ids.contains($0.id) }
        let urls = entries.map { fileURL(spaceID: spaceID, entry: $0) }
        let filesDir = filesDirectory(spaceID)
        await Task.detached(priority: .userInitiated) {
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
            SharedSpaceStore.syncDirectoryBestEffort(filesDir)
        }.value
    }

    func importOneFile(
        spaceID: UUID,
        sourceURL: URL,
        displayName: String,
        sourceAccount: Account?,
        sourceAccountNameOverride: String? = nil
    ) async -> Result<SharedFileEntry, ImportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        // Binding gate at the store boundary, not only in
        // the UI: a non-bound (or absent) acting account
        // imports nothing.
        guard let sourceAccount,
              canUse(
                  spaceID: spaceID, accountID: sourceAccount.id
              ) else {
            releaseMutationLock(token)
            return .failure(.notBound)
        }
        let result = await importOneFile(
            spaceID: spaceID,
            sourceURL: sourceURL,
            displayName: displayName,
            sourceAccount: sourceAccount,
            sourceAccountNameOverride: sourceAccountNameOverride,
            persistManifestAfter: true
        )
        releaseMutationLock(token)
        return result
    }

    /// Batch variant: with `persistManifestAfter: false` the entry
    /// is appended in memory only and the caller must persist the
    /// manifest once for the batch (see `importFiles`), rolling
    /// the batch back if that persist fails.
    private func importOneFile(
        spaceID: UUID,
        sourceURL: URL,
        displayName: String,
        sourceAccount: Account?,
        sourceAccountNameOverride: String? = nil,
        persistManifestAfter: Bool
    ) async -> Result<SharedFileEntry, ImportError> {
        guard space(id: spaceID) != nil else { return .failure(.unreadable) }
        guard (entriesBySpace[spaceID]?.count ?? 0) < Self.maxEntriesPerSpace else {
            return .failure(.spaceFull)
        }
        // Security-scoped access is held across the awaited copy
        // (the defer runs only when this function returns) and
        // always released.
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if scoped { sourceURL.stopAccessingSecurityScopedResource() }
        }
        // Stat + volume-capacity checks off the main actor (a
        // batch paid both per file on it); the security scope
        // above stays held across the await.
        let root = rootDirectory
        let check = await Task.detached(priority: .userInitiated) {
            () -> (isRegular: Bool?, size: Int64?, fits: Bool) in
            let values = try? sourceURL.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey]
            )
            let size = values?.fileSize.map(Int64.init)
            let fits = size.map {
                SharedSpaceStore.hasAvailableSpace(
                    forBytes: $0, at: root
                )
            } ?? true
            return (values?.isRegularFile, size, fits)
        }.value
        if Task.isCancelled { return .failure(.cancelled) }
        if check.isRegular == false {
            return .failure(.unreadable)
        }
        if let size = check.size, size > Self.maxFileSize {
            return .failure(.tooLarge)
        }
        // Refuse up front when the copy cannot fit, instead of
        // filling the disk and failing mid-copy.
        if check.size != nil, !check.fits {
            return .failure(.insufficientDisk)
        }
        return await importEntry(
            spaceID: spaceID,
            displayName: displayName,
            sourceAccount: sourceAccount,
            sourceAccountNameOverride: sourceAccountNameOverride,
            payload: .file(
                sourceURL: sourceURL,
                expectedSize: check.size ?? 0
            ),
            persistManifestAfter: persistManifestAfter
        )
    }

    /// Imports in-memory data (photo library images, pasted text).
    /// The bytes are written straight to their destination off the
    /// main actor; the old path wrote up to 256MB to a temporary
    /// file on the main actor and then copied it a second time.
    func importData(
        spaceID: UUID,
        data: Data,
        displayName: String,
        actingAccount: Account?
    ) async -> Result<SharedFileEntry, ImportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await importDataImpl(
            spaceID: spaceID, data: data,
            displayName: displayName,
            actingAccount: actingAccount
        )
        releaseMutationLock(token)
        return result
    }

    private func importDataImpl(
        spaceID: UUID,
        data: Data,
        displayName: String,
        actingAccount: Account?
    ) async -> Result<SharedFileEntry, ImportError> {
        guard let actingAccount, canUse(spaceID: spaceID, accountID: actingAccount.id) else {
            return .failure(.notBound)
        }
        guard Int64(data.count) <= Self.maxFileSize else { return .failure(.tooLarge) }
        let root = rootDirectory
        let byteCount = Int64(data.count)
        let fits = await Task.detached(priority: .userInitiated) {
            SharedSpaceStore.hasAvailableSpace(
                forBytes: byteCount, at: root
            )
        }.value
        if Task.isCancelled { return .failure(.cancelled) }
        guard fits else {
            return .failure(.insufficientDisk)
        }
        return await importEntry(
            spaceID: spaceID,
            displayName: displayName,
            sourceAccount: actingAccount,
            sourceAccountNameOverride: nil,
            payload: .data(data),
            persistManifestAfter: true
        )
    }

    private enum ImportPayload {
        case file(sourceURL: URL, expectedSize: Int64)
        case data(Data)
    }

    /// Shared import core for file copies and in-memory data. All
    /// byte movement (stream copy / data write, both fsynced),
    /// directory creation, the text-summary read and the
    /// manifest persist run off the main actor; the main actor
    /// only does the cheap bookkeeping (name allocation, entry
    /// append). With `persistManifestAfter: false` the caller
    /// owns that persist.
    private func importEntry(
        spaceID: UUID,
        displayName: String,
        sourceAccount: Account?,
        sourceAccountNameOverride: String?,
        payload: ImportPayload,
        persistManifestAfter: Bool
    ) async -> Result<SharedFileEntry, ImportError> {
        // Degraded manifest: refuse before copying any bytes, so
        // the failure is explicit and nothing is staged into a
        // space whose entry index must not be overwritten.
        if Task.isCancelled { return .failure(.cancelled) }
        guard !degradedSpaceIDs.contains(spaceID) else {
            saveError = "space_degraded_note"
            return .failure(.saveFailed)
        }
        guard space(id: spaceID) != nil else { return .failure(.unreadable) }
        guard (entriesBySpace[spaceID]?.count ?? 0) < Self.maxEntriesPerSpace else {
            return .failure(.spaceFull)
        }
        // Per-space total cap, checked before copying when
        // the size is known and again on the written bytes.
        let knownSize: Int64
        switch payload {
        case .file(_, let expectedSize): knownSize = expectedSize
        case .data(let data): knownSize = Int64(data.count)
        }
        if knownSize > 0,
           totalSize(for: spaceID) > Self.maxTotalBytesPerSpace - knownSize {
            return .failure(.spaceFull)
        }
        let cleanName = Self.sanitizedFileName(displayName)
        let ext = (cleanName as NSString).pathExtension
        let entryID = UUID()
        let storedName = ext.isEmpty
            ? entryID.uuidString
            : "\(entryID.uuidString).\(ext.lowercased())"
        let destination = filesDirectory(spaceID).appendingPathComponent(storedName)
        // Directory creation off the main actor, then re-validate
        // before any byte moves: if the space was deleted while
        // creation ran, fail instead of copying into a recreated
        // directory. The copy itself never creates directories,
        // so a deletion mid-copy cannot resurrect the tree.
        let filesDir = filesDirectory(spaceID)
        let spaceDir = spaceDirectory(spaceID)
        let created = await Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.createDirectory(
                    at: filesDir,
                    withIntermediateDirectories: true
                )
                // The files/ entry itself must be durable
                // before any manifest can reference bytes in it.
                try SharedSpaceStore.syncDirectoryThrowing(filesDir)
                try SharedSpaceStore.syncDirectoryThrowing(spaceDir)
                return true
            } catch {
                return false
            }
        }.value
        if Task.isCancelled { return .failure(.cancelled) }
        guard created else { return .failure(.saveFailed) }
        guard space(id: spaceID) != nil else {
            return .failure(.saveFailed)
        }
        guard (entriesBySpace[spaceID]?.count ?? 0) < Self.maxEntriesPerSpace else {
            return .failure(.spaceFull)
        }

        let mime = Self.mimeType(forFileName: cleanName)
        let kind = SharedFileKind.detect(fileName: cleanName, mimeType: mime)
        let progressGeneration = beginImportProgress(name: cleanName)
        let writtenSize: Int64?
        switch payload {
        case .file(let sourceURL, let expectedSize):
            writtenSize = await Self.copyFile(
                from: sourceURL,
                to: destination,
                expectedSize: expectedSize
            ) { [weak self] fraction in
                Task { @MainActor in
                    self?.updateImportProgress(
                        fraction, generation: progressGeneration
                    )
                }
            }
        case .data(let data):
            writtenSize = await Self.writeData(data, to: destination)
        }
        // Generation-guarded clear: a progress callback queued
        // before this point cannot resurrect the progress bar.
        clearImportProgress(generation: progressGeneration)
        if Task.isCancelled {
            await Self.removeFileDetached(destination)
            return .failure(.cancelled)
        }
        guard let writtenSize else {
            await Self.removeFileDetached(destination)
            return .failure(.unreadable)
        }
        // Fsync the files/ directory entry for the new file
        // before the manifest may reference it: fsyncing only
        // the file bytes left a crash window where the
        // manifest survived but the directory entry did not.
        // Failure here is still pre-commit, so abort cleanly.
        let directorySynced = await Task.detached(
            priority: .userInitiated
        ) { () -> Bool in
            do {
                try SharedSpaceStore.syncDirectoryThrowing(filesDir)
                return true
            } catch {
                return false
            }
        }.value
        guard directorySynced else {
            await Self.removeFileDetached(destination)
            return .failure(
                Task.isCancelled ? .cancelled : .saveFailed
            )
        }
        if Task.isCancelled {
            await Self.removeFileDetached(destination)
            return .failure(.cancelled)
        }
        guard writtenSize <= Self.maxFileSize else {
            await Self.removeFileDetached(destination)
            return .failure(.tooLarge)
        }
        guard totalSize(for: spaceID)
                <= Self.maxTotalBytesPerSpace - writtenSize else {
            await Self.removeFileDetached(destination)
            return .failure(.spaceFull)
        }
        let summary: String
        if kind == .text {
            summary = await Task.detached(priority: .userInitiated) {
                Self.textSummary(fileURL: destination, kind: kind)
            }.value
        } else {
            summary = ""
        }
        // The space may have been deleted, or filled by a
        // concurrent import, while the bytes were being written
        // off the main actor. Re-validate before appending so a
        // deleted space is never resurrected in `entriesBySpace`
        // (or in a manifest written into its recreated directory)
        // and the entry cap is never exceeded. No suspension
        // point between here and the append.
        if Task.isCancelled {
            await Self.removeFileDetached(destination)
            return .failure(.cancelled)
        }
        guard space(id: spaceID) != nil else {
            await Self.removeFileDetached(destination)
            return .failure(.saveFailed)
        }
        if let sourceAccount,
           !canUse(spaceID: spaceID, accountID: sourceAccount.id) {
            await Self.removeFileDetached(destination)
            return .failure(.notBound)
        }
        guard (entriesBySpace[spaceID]?.count ?? 0) < Self.maxEntriesPerSpace else {
            await Self.removeFileDetached(destination)
            return .failure(.spaceFull)
        }

        let entry = SharedFileEntry(
            id: entryID,
            fileName: uniqueDisplayName(cleanName, in: spaceID),
            storedFileName: storedName,
            size: writtenSize,
            kind: kind,
            mimeType: mime,
            summary: summary,
            sourceAccountID: sourceAccount?.id,
            // Snapshot the shareable name, never displayName: the
            // detected email/phone must not ride along into
            // manifests, feed bundles or exported zips.
            sourceAccountName: sourceAccount?.shareableName
                ?? sourceAccountNameOverride,
            createdAt: Date()
        )
        entriesBySpace[spaceID, default: []].append(entry)
        if persistManifestAfter {
            guard await persistManifest(spaceID: spaceID) else {
                await rollbackImportedEntries([entry], spaceID: spaceID)
                return .failure(
                    Task.isCancelled ? .cancelled : .saveFailed
                )
            }
            // Deleted while the persist was queued: not a
            // success, however durably the manifest landed.
            guard batchStillPresent([entry], spaceID: spaceID) else {
                await rollbackImportedEntries([entry], spaceID: spaceID)
                return .failure(.saveFailed)
            }
        }
        return .success(entry)
    }

    /// Writes in-memory bytes straight to the destination off the
    /// main actor and fsyncs before returning, so a manifest
    /// persisted afterwards never points at unflushed bytes (the
    /// same ordering `copyFile` gives file imports). The
    /// destination is a fresh UUID name no manifest references
    /// yet, so a non-atomic write is safe: a partial file left by
    /// a failure or crash is an unlisted orphan the caller
    /// removes. Returns the byte count, or nil on failure.
    private nonisolated static func writeData(
        _ data: Data,
        to destination: URL
    ) async -> Int64? {
        await runCancellableDetached { () -> Int64? in
            do {
                guard FileManager.default.createFile(
                    atPath: destination.path, contents: nil
                ) else {
                    return nil
                }
                let handle = try FileHandle(forWritingTo: destination)
                do {
                    // Chunked slices (shared storage, no copy): one
                    // 256MB write call can stall on flash writeback
                    // and gives no chance to fail partway cleanly.
                    var offset = 0
                    while offset < data.count {
                        if Task.isCancelled { throw CancellationError() }
                        let end = min(offset + (1 << 20), data.count)
                        try handle.write(contentsOf: data[
                            (data.startIndex + offset)..<(data.startIndex + end)
                        ])
                        offset = end
                    }
                    try handle.synchronize()
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
                return Int64(data.count)
            } catch {
                return nil
            }
        }
    }

    /// Best-effort removal of a (potentially large) failed-import
    /// file off the main actor.
    private nonisolated static func removeFileDetached(_ url: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
            SharedSpaceStore.syncDirectoryBestEffort(
                url.deletingLastPathComponent()
            )
        }.value
    }

    /// Pasted clipboard text becomes a .txt entry, or .json when the
    /// text parses as JSON (reference behavior).
    func importPastedText(
        spaceID: UUID,
        text: String,
        actingAccount: Account?
    ) async -> Result<SharedFileEntry, ImportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await importPastedTextImpl(
            spaceID: spaceID, text: text,
            actingAccount: actingAccount
        )
        releaseMutationLock(token)
        return result
    }

    private func importPastedTextImpl(
        spaceID: UUID,
        text: String,
        actingAccount: Account?
    ) async -> Result<SharedFileEntry, ImportError> {
        // Size gate first, on the UTF-8 count (no copy): the old
        // path trimmed (copy), JSON-parsed Data(trimmed.utf8)
        // (copy) and built Data(text.utf8) (copy) on the main
        // actor before the 256MB check ever ran.
        guard Int64(text.utf8.count) <= Self.maxFileSize else {
            return .failure(.tooLarge)
        }
        // Whitespace scan + UTF-8 copy off the main actor: at
        // the 256MB cap both are whole-paste passes.
        let data = await Task.detached(priority: .userInitiated) {
            () -> Data? in
            guard text.contains(where: { !$0.isWhitespace }) else {
                return nil
            }
            return Data(text.utf8)
        }.value
        if Task.isCancelled { return .failure(.cancelled) }
        guard let data else { return .failure(.unreadable) }
        return await importPastedDataImpl(
            spaceID: spaceID,
            data: data,
            actingAccount: actingAccount
        )
    }

    /// Clipboard entry point that never materializes the paste as
    /// a String: the caller hands over the pasteboard's UTF-8
    /// bytes (one copy, size-checked here before any conversion),
    /// JSON detection is bounded to small pastes, and the write
    /// itself is chunked off the main actor via `importData`.
    func importPastedData(
        spaceID: UUID,
        data: Data,
        actingAccount: Account?
    ) async -> Result<SharedFileEntry, ImportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await importPastedDataImpl(
            spaceID: spaceID, data: data,
            actingAccount: actingAccount
        )
        releaseMutationLock(token)
        return result
    }

    private func importPastedDataImpl(
        spaceID: UUID,
        data: Data,
        actingAccount: Account?
    ) async -> Result<SharedFileEntry, ImportError> {
        guard Int64(data.count) <= Self.maxFileSize else {
            return .failure(.tooLarge)
        }
        // Content scan + JSON sniff off the main actor: the
        // scan is a whole-paste pass at the cap, and the sniff
        // parses up to 4MB.
        let sniff = await Task.detached(priority: .userInitiated) {
            () -> (hasContent: Bool, isJSON: Bool) in
            // Non-whitespace byte exists? (UTF-8 continuation/
            // lead bytes are all > 0x20, so this also accepts
            // non-ASCII text; a paste of only Unicode spaces is
            // the one case that slips through as a near-empty
            // .txt.)
            let hasContent = data.contains(where: { $0 > 0x20 })
            // JSON sniffing parses the whole paste; only worth
            // it for small ones. A multi-MB paste is .txt.
            let isJSON = data.count <= 4 * 1024 * 1024
                && (try? JSONSerialization.jsonObject(
                    with: data
                )) != nil
            return (hasContent, isJSON)
        }.value
        if Task.isCancelled { return .failure(.cancelled) }
        guard sniff.hasContent else {
            return .failure(.unreadable)
        }
        let isJSON = sniff.isJSON
        let stamp = Self.fileNameTimestamp()
        let name = isJSON ? "pasted-\(stamp).json" : "pasted-\(stamp).txt"
        return await importDataImpl(
            spaceID: spaceID,
            data: data,
            displayName: name,
            actingAccount: actingAccount
        )
    }

    /// Stream copy off the main actor. Returns bytes copied, or nil on
    /// failure. Progress is reported as a 0...1 fraction when the
    /// expected size is known.
    private nonisolated static func copyFile(
        from source: URL,
        to destination: URL,
        expectedSize: Int64,
        progress: @escaping @Sendable (Double) -> Void
    ) async -> Int64? {
        await runCancellableDetached { () -> Int64? in
            let fm = FileManager.default
            guard fm.createFile(atPath: destination.path, contents: nil),
                  let reader = try? FileHandle(forReadingFrom: source),
                  let writer = try? FileHandle(forWritingTo: destination) else {
                return nil
            }
            defer {
                try? reader.close()
                try? writer.close()
            }
            var total: Int64 = 0
            var lastReported = -1.0
            do {
                while true {
                    if Task.isCancelled { return nil }
                    let chunk = try reader.read(upToCount: 1 << 20) ?? Data()
                    if chunk.isEmpty { break }
                    try writer.write(contentsOf: chunk)
                    total += Int64(chunk.count)
                    if total > maxFileSize {
                        return total
                    }
                    if expectedSize > 0 {
                        let fraction = min(1, Double(total) / Double(expectedSize))
                        if fraction - lastReported >= 0.02 {
                            lastReported = fraction
                            progress(fraction)
                        }
                    }
                }
                try writer.synchronize()
            } catch {
                return nil
            }
            if Task.isCancelled { return nil }
            progress(1)
            return total
        }
    }

    // MARK: Entry mutations

    @discardableResult
    func renameEntry(spaceID: UUID, entryID: UUID, name: String) async -> Bool {
        await renameEntryOutcome(
            spaceID: spaceID, entryID: entryID, name: name
        ) == .success
    }

    func renameEntryOutcome(
        spaceID: UUID, entryID: UUID, name: String
    ) async -> MutationOutcome {
        guard let token = await acquireMutationLock() else {
            return .cancelled
        }
        let result = await renameEntryImpl(
            spaceID: spaceID, entryID: entryID, name: name
        )
        releaseMutationLock(token)
        return result
    }

    private func renameEntryImpl(
        spaceID: UUID, entryID: UUID, name: String
    ) async -> MutationOutcome {
        guard !degradedSpaceIDs.contains(spaceID) else {
            saveError = "space_degraded_note"
            return .failed
        }
        let clean = Self.sanitizedFileName(name)
        guard !clean.isEmpty,
              var entries = entriesBySpace[spaceID],
              let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return Task.isCancelled ? .cancelled : .failed
        }
        let old = entries[index].fileName
        let oldKind = entries[index].kind
        // Renaming onto a sibling's name would make feed/export
        // bundles carry two entries under one path; uniquify the
        // same way imports do instead of allowing the collision.
        let finalName = uniqueDisplayName(clean, in: spaceID, excluding: entryID)
        entries[index].fileName = finalName
        entries[index].kind = SharedFileKind.detect(
            fileName: finalName,
            mimeType: entries[index].mimeType
        )
        entriesBySpace[spaceID] = entries
        if await persistManifest(spaceID: spaceID) {
            // Deleted (space or entry) while queued: not a
            // success the caller may report.
            return entriesBySpace[spaceID]?
                .first(where: { $0.id == entryID })?.fileName == finalName
                ? .success : .failed
        }
        // Roll back only our own change, never a newer rename
        // or a deletion that landed meanwhile.
        if var current = entriesBySpace[spaceID],
           let currentIndex = current.firstIndex(
               where: { $0.id == entryID }
           ),
           current[currentIndex].fileName == finalName {
            current[currentIndex].fileName = old
            current[currentIndex].kind = oldKind
            entriesBySpace[spaceID] = current
        }
        return Task.isCancelled ? .cancelled : .failed
    }

    /// Returns false (and keeps the entry) when the manifest
    /// persist fails, so the UI never reports a deletion a
    /// relaunch would resurrect.
    @discardableResult
    func deleteEntry(spaceID: UUID, entryID: UUID) async -> Bool {
        await deleteEntryOutcome(spaceID: spaceID, entryID: entryID)
            == .success
    }

    func deleteEntryOutcome(
        spaceID: UUID, entryID: UUID
    ) async -> MutationOutcome {
        guard let token = await acquireMutationLock() else {
            return .cancelled
        }
        let result = await deleteEntryImpl(
            spaceID: spaceID, entryID: entryID
        )
        releaseMutationLock(token)
        return result
    }

    private func deleteEntryImpl(
        spaceID: UUID, entryID: UUID
    ) async -> MutationOutcome {
        guard !degradedSpaceIDs.contains(spaceID) else {
            saveError = "space_degraded_note"
            return .failed
        }
        guard var entries = entriesBySpace[spaceID],
              let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return Task.isCancelled ? .cancelled : .failed
        }
        let entry = entries.remove(at: index)
        entriesBySpace[spaceID] = entries
        guard await persistManifest(spaceID: spaceID) else {
            // Reinsert only if the space still exists and the
            // entry was not re-added meanwhile.
            if var current = entriesBySpace[spaceID],
               !current.contains(where: { $0.id == entryID }) {
                current.insert(entry, at: min(index, current.count))
                entriesBySpace[spaceID] = current
            }
            return Task.isCancelled ? .cancelled : .failed
        }
        // Manifest no longer references the file; unlinking a
        // 256MB entry need not block the main actor. If the
        // whole space was deleted meanwhile, its directory
        // removal covers this file too.
        let url = fileURL(spaceID: spaceID, entry: entry)
        let filesDir = filesDirectory(spaceID)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
            SharedSpaceStore.syncDirectoryBestEffort(filesDir)
        }
        // The entry is gone from the landed manifest either
        // way, even if the whole space was deleted meanwhile.
        return .success
    }

    // MARK: Feed payload preparation

    /// Builds the payload for feeding: the file itself for a single
    /// entry, or a ZIP bundle (manifest + README_HANDOFF.txt + files)
    /// for several, per the reference design. Also stages a copy under
    /// Documents/SharedSpaceFeed so the user can pick it manually from
    /// the page's own file picker when JS feeding fails.
    struct FeedPayload: Sendable {
        var fileName: String
        var mimeType: String
        var data: Data?
        var stagedURL: URL?
        var totalSize: Int64
    }

    /// Feed outcome distinguishing cancellation from an
    /// unavailable payload, so callers do not report a
    /// cancelled feed as a save/feed failure. The legacy
    /// `prepareFeedPayloadAsync` nil wrapper is kept for
    /// existing callers; new callers should use the outcome.
    enum FeedPayloadOutcome: Sendable {
        case payload(FeedPayload)
        case cancelled
        case unavailable
    }

    /// Builds the payload off the main thread: file reads, ZIP
    /// assembly and the staging copy run in a detached task.
    /// Only the cheap snapshot of space/entries/paths happens
    /// on the main actor; everything handed to the detached
    /// task is a Sendable value, so later store mutations
    /// cannot race the build. (The old synchronous wrapper,
    /// which ran all of this on the caller's actor, had no
    /// callers and is gone.)
    func prepareFeedPayloadAsync(
        spaceID: UUID,
        entryIDs: [UUID],
        handoffPrompt: String
    ) async -> FeedPayload? {
        switch await prepareFeedPayloadOutcome(
            spaceID: spaceID, entryIDs: entryIDs,
            handoffPrompt: handoffPrompt
        ) {
        case .payload(let payload): return payload
        case .cancelled, .unavailable: return nil
        }
    }

    func prepareFeedPayloadOutcome(
        spaceID: UUID,
        entryIDs: [UUID],
        handoffPrompt: String
    ) async -> FeedPayloadOutcome {
        guard let token = await acquireMutationLock() else {
            return .cancelled
        }
        let result = await prepareFeedPayloadImpl(
            spaceID: spaceID, entryIDs: entryIDs,
            handoffPrompt: handoffPrompt
        )
        releaseMutationLock(token)
        return result
    }

    private func prepareFeedPayloadImpl(
        spaceID: UUID,
        entryIDs: [UUID],
        handoffPrompt: String
    ) async -> FeedPayloadOutcome {
        if Task.isCancelled { return .cancelled }
        guard let job = feedPayloadJob(
            spaceID: spaceID, entryIDs: entryIDs, handoffPrompt: handoffPrompt
        ) else {
            return Task.isCancelled ? .cancelled : .unavailable
        }
        // Cancellable detached build: cancellation reaches the
        // ZIP streaming / staging copy loops instead of the
        // build running to completion after the page is gone.
        let payload = await Self.runCancellableDetached {
            Self.buildFeedPayload(job)
        }
        guard let payload else {
            return Task.isCancelled ? .cancelled : .unavailable
        }
        if Task.isCancelled {
            if let staged = payload.stagedURL {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: staged)
                }
            }
            return .cancelled
        }
        // The space (or a selected entry) may have been deleted
        // while the bundle was building: feeding its staged
        // copy afterwards would deliver files from a space the
        // user just deleted. Discard the staged copy and fail.
        guard batchStillPresent(
            job.files.map(\.entry), spaceID: spaceID
        ) else {
            if let staged = payload.stagedURL {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: staged)
                }
            }
            return .unavailable
        }
        return .payload(payload)
    }

    /// Sendable snapshot of everything the payload build needs.
    private struct FeedPayloadJob: Sendable {
        var space: SharedSpace
        var files: [EntryFile]
        var handoffPrompt: String
        var manualPickDirectory: URL
    }

    private struct EntryFile: Sendable {
        var entry: SharedFileEntry
        var url: URL
    }

    private func feedPayloadJob(
        spaceID: UUID,
        entryIDs: [UUID],
        handoffPrompt: String
    ) -> FeedPayloadJob? {
        guard let space = space(id: spaceID) else { return nil }
        let selected = entries(for: spaceID).filter { entryIDs.contains($0.id) }
        // Every requested entry must be present; feeding a silent
        // subset of what the user picked is a failure, not a success.
        guard !selected.isEmpty,
              selected.count == Set(entryIDs).count else { return nil }
        return FeedPayloadJob(
            space: space,
            files: selected.map {
                EntryFile(entry: $0, url: fileURL(spaceID: spaceID, entry: $0))
            },
            handoffPrompt: handoffPrompt,
            manualPickDirectory: manualPickDirectory
        )
    }

    private nonisolated static func buildFeedPayload(
        _ job: FeedPayloadJob
    ) -> FeedPayload? {
        if Task.isCancelled { return nil }
        let space = job.space
        let selected = job.files.map(\.entry)
        let fm = FileManager.default

        if job.files.count == 1, let file = job.files.first {
            let entry = file.entry
            let url = file.url
            // The stored bytes must exist at exactly the recorded
            // size; a missing/truncated source is unavailable, not
            // a payload that later masquerades as "too large".
            guard entry.size >= 0,
                  let attributes = try? fm.attributesOfItem(atPath: url.path),
                  let actualSize = attributes[.size] as? NSNumber,
                  actualSize.int64Value == entry.size else {
                return nil
            }
            let staged = stageForManualPick(
                sourceURL: url,
                displayName: entry.fileName,
                in: job.manualPickDirectory
            )
            if Task.isCancelled {
                if let staged { try? fm.removeItem(at: staged) }
                return nil
            }
            if entry.size <= maxFeedSize {
                guard let data = try? Data(contentsOf: url),
                      Int64(data.count) == entry.size else {
                    return nil
                }
                return FeedPayload(
                    fileName: entry.fileName,
                    mimeType: entry.mimeType,
                    data: data,
                    stagedURL: staged,
                    totalSize: Int64(data.count)
                )
            }
            // Over the in-page cap the staged copy is the only
            // delivery path; without it there is nothing to feed.
            guard let staged else { return nil }
            return FeedPayload(
                fileName: entry.fileName,
                mimeType: entry.mimeType,
                data: nil,
                stagedURL: staged,
                totalSize: entry.size
            )
        }

        // Multi-file bundle, streamed straight into the staged
        // ZIP on disk. The old path read every file into a
        // `[Data]` (up to the 64MB bundle cap), assembled a
        // second whole-archive `Data` of the same size, then
        // wrote that out -- over 128MB resident at the cap,
        // before the staged copy. Here the only bytes in memory
        // are the manifest, the central directory and one 1MB
        // copy chunk; the archive is read back into memory only
        // when it fits the 10MB in-page feed cap. The bundle
        // cap itself is unchanged: larger selections should be
        // fed one file at a time.
        let bundleCap: Int64 = 64 * 1024 * 1024
        guard selected.allSatisfy({ $0.size >= 0 }) else { return nil }
        let declaredTotal = selected.reduce(Int64(0)) { $0 + $1.size }
        guard declaredTotal <= bundleCap else { return nil }
        var fileEntries: [(path: String, url: URL, size: Int64)] = []
        fileEntries.reserveCapacity(job.files.count)
        var manifestEntries: [[String: Any]] = []
        manifestEntries.reserveCapacity(job.files.count)
        var usedNames: Set<String> = []
        usedNames.reserveCapacity(job.files.count)
        var total: Int64 = 0
        for file in job.files {
            if Task.isCancelled { return nil }
            // All-or-nothing: a missing/unreadable/changed source
            // fails the whole bundle instead of silently shipping
            // a partial one under a complete-looking manifest.
            // Pre-check the on-disk size against the recorded
            // size and the remaining bundle cap before streaming;
            // the writer re-counts the bytes it actually copies
            // and aborts if a file changes size mid-stream.
            guard file.entry.size >= 0,
                  file.entry.size <= bundleCap - total,
                  let attributes = try? fm.attributesOfItem(
                      atPath: file.url.path
                  ),
                  let actualSize = attributes[.size] as? NSNumber,
                  actualSize.int64Value == file.entry.size else {
                return nil
            }
            total += file.entry.size
            // Same display names get distinct archive paths so no
            // entry's bytes can stand in for another's; the
            // manifest records the actual path and size shipped.
            let path = uniqueZipPath(
                fileName: file.entry.fileName,
                usedNames: &usedNames
            )
            fileEntries.append(
                (path: path, url: file.url, size: file.entry.size)
            )
            manifestEntries.append([
                "id": file.entry.id.uuidString,
                "name": file.entry.fileName,
                "kind": file.entry.kind.rawValue,
                "size": NSNumber(value: file.entry.size),
                "summary": file.entry.summary,
                "sourceAccountName": sanitizedSourceAccountName(file.entry.sourceAccountName),
                "file": path
            ])
        }
        guard fileEntries.count == job.files.count,
              !fileEntries.isEmpty else {
            return nil
        }
        let manifest: [String: Any] = [
            "version": 1,
            "space": space.name,
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "entries": manifestEntries
        ]
        let handoffData = Data(job.handoffPrompt.utf8)
        guard let manifestData = try? JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        ), manifestData.count <= 8 * 1024 * 1024,
           handoffData.count <= 1024 * 1024 else {
            return nil
        }
        var zipEntries: [(path: String, source: StoredZipSource)] = []
        zipEntries.reserveCapacity(fileEntries.count + 2)
        zipEntries.append(
            (path: "manifest.json", source: .data(manifestData))
        )
        for file in fileEntries {
            zipEntries.append((
                path: file.path,
                source: .file(file.url, expectedSize: file.size)
            ))
        }
        zipEntries.append((
            path: "README_HANDOFF.txt",
            source: .data(handoffData)
        ))
        // Prune before writing so reclaimed staged copies make
        // room for a cap-size bundle, and refuse up front when
        // the staged archive cannot fit.
        ensureManualPickDirectory(job.manualPickDirectory)
        pruneStagedCopies(in: job.manualPickDirectory)
        let headerOverhead = Int64(zipEntries.count) * 1024
        guard hasAvailableSpace(
            forBytes: total + Int64(manifestData.count)
                + Int64(handoffData.count) + headerOverhead,
            at: job.manualPickDirectory
        ) else {
            return nil
        }
        // Written under a temp name and renamed to its staged
        // name only once complete, so a failed build never
        // leaves a partial bundle where the user could pick it.
        let tmp = job.manualPickDirectory
            .appendingPathComponent(".feed-\(UUID().uuidString).tmp")
        guard streamStoredZip(entries: zipEntries, to: tmp) else {
            try? fm.removeItem(at: tmp)
            return nil
        }
        excludeFromBackup(tmp)
        let bundleSize = (try? fm.attributesOfItem(
            atPath: tmp.path
        )[.size] as? NSNumber)?.int64Value
        guard let bundleSize, bundleSize > 0 else {
            try? fm.removeItem(at: tmp)
            return nil
        }
        let bundleName = "\(sanitizedFileName(space.name))-bundle.zip"
        var staged: URL?
        for _ in 0..<8 {
            let destination = uniqueStageDestination(
                displayName: bundleName,
                in: job.manualPickDirectory
            )
            do {
                try fm.moveItem(at: tmp, to: destination)
                staged = destination
                break
            } catch {
                if !fm.fileExists(atPath: tmp.path) { break }
            }
        }
        // Read back only what the in-page feed can carry. Over
        // the cap, the staged bundle is the only delivery path;
        // a payload with neither data nor a staged file must
        // not be reported as a (too-large) success. If staging
        // the rename failed but the bundle fits in-page, the
        // bytes are still deliverable from the temp file.
        var data: Data?
        if bundleSize <= maxFeedSize {
            let source = staged ?? tmp
            if let bytes = try? Data(contentsOf: source),
               Int64(bytes.count) == bundleSize {
                data = bytes
            }
        }
        if staged == nil {
            try? fm.removeItem(at: tmp)
        }
        guard staged != nil || data != nil else { return nil }
        return FeedPayload(
            fileName: bundleName,
            mimeType: "application/zip",
            data: data,
            stagedURL: staged,
            totalSize: bundleSize
        )
    }

    /// Pure path computation, no IO: this runs on the main
    /// actor when a feed/export job is snapshotted. The
    /// directory is created (and excluded from backup) by
    /// `ensureManualPickDirectory` inside the detached build.
    private var manualPickDirectory: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return documents.appendingPathComponent(
            "SharedSpaceFeed", isDirectory: true
        )
    }

    private nonisolated static func ensureManualPickDirectory(
        _ directory: URL
    ) {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        // Staged copies are transient manual-pick aids, not user
        // documents: keep them out of iCloud/device backups.
        excludeFromBackup(directory)
    }

    /// Deletes staged copies older than a day and keeps at most
    /// the newest 20, so feed/export staging cannot accumulate
    /// sensitive file copies in Documents indefinitely. A copy
    /// staged for manual picking stays available for the day it
    /// was created; the space itself always holds the original.
    private nonisolated static func pruneStagedCopies(in directory: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else {
            return
        }
        let now = Date()
        let dayCutoff = now.addingTimeInterval(-24 * 60 * 60)
        // Count-based pruning must not delete a copy staged
        // moments ago that the user may still be about to pick
        // (the old code deleted everything past the newest 20
        // regardless of age, racing the manual-pick flow and
        // any in-flight feed holding that staged URL). Excess
        // copies become deletable after an hour; the 24h rule
        // is unchanged. Temp build files are never pickable,
        // so an hour-old one is crash debris.
        let excessCutoff = now.addingTimeInterval(-10 * 60)
        var staged: [(url: URL, modified: Date, identity: String?)] = []
        for name in names {
            let url = directory.appendingPathComponent(name)
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            guard (attributes?[.type] as? FileAttributeType) == .typeRegular else {
                continue
            }
            let modified = (attributes?[.modificationDate] as? Date) ?? .distantPast
            if name.hasPrefix(".feed-") || name.hasPrefix(".export-")
                || name.hasPrefix(".salvage-") {
                if modified < excessCutoff {
                    removeIfUnchanged(url, modified: modified)
                }
                continue
            }
            staged.append((url, modified, fileIdentity(of: url)))
        }
        staged.sort { $0.modified > $1.modified }
        // Count and total-bytes caps: 20 staged copies at the
        // 512MB export cap was up to 10GB of accumulation.
        // Newest copies stay pickable; older excess (past a
        // 10-minute grace for an in-flight manual pick) goes.
        var keptBytes: Int64 = 0
        for (index, item) in staged.enumerated() {
            let itemSize = ((try? fm.attributesOfItem(
                atPath: item.url.path
            ))?[.size] as? NSNumber)?.int64Value ?? 0
            let expired = item.modified < dayCutoff
            let excess = (index >= 10
                || keptBytes > 2 * 1024 * 1024 * 1024)
                && item.modified < excessCutoff
            if !expired, !excess {
                keptBytes += itemSize
                continue
            }
            // Re-validate identity + mtime immediately before
            // removal: a same-named copy re-staged since the
            // listing is a different file and must survive.
            guard fileIdentity(of: item.url) == item.identity,
                  item.identity != nil else { continue }
            removeIfUnchanged(item.url, modified: item.modified)
        }
    }

    /// Removes `url` only if its mtime still matches the one
    /// observed at listing time (prune age-gate race guard).
    private nonisolated static func removeIfUnchanged(
        _ url: URL, modified: Date
    ) {
        let fm = FileManager.default
        let current = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate]
            as? Date
        guard current == modified else { return }
        try? fm.removeItem(at: url)
    }

    private nonisolated static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Source-account name safe for a manifest that leaves the app
    /// (feed bundle, exported zip): entries recorded by older
    /// builds may hold the detected email/phone (displayName).
    /// An email is reduced to its local part, a bare phone number
    /// is dropped, anything else is length-capped.
    private nonisolated static func sanitizedSourceAccountName(
        _ name: String?
    ) -> String {
        guard let name else { return "" }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = trimmed.firstIndex(of: "@") {
            return String(trimmed[..<at].prefix(32))
        }
        let phoneCharacters = CharacterSet(charactersIn: "+0123456789 ()-")
        if trimmed.count >= 7,
           trimmed.unicodeScalars.allSatisfy({ phoneCharacters.contains($0) }) {
            return ""
        }
        return String(trimmed.prefix(64))
    }

    /// Staging destination that never overwrites an earlier staged
    /// file: two same-named entries (or exports) staged in sequence
    /// must not silently replace each other's bytes at one path the
    /// user may still pick from manually.
    private nonisolated static func uniqueStageDestination(
        displayName: String,
        in directory: URL
    ) -> URL {
        let fm = FileManager.default
        let clean = sanitizedFileName(displayName)
        var candidate = directory.appendingPathComponent(clean)
        var index = 2
        while fm.fileExists(atPath: candidate.path) {
            let ext = (clean as NSString).pathExtension
            let stem = (clean as NSString).deletingPathExtension
            let name = ext.isEmpty
                ? "\(stem) (\(index))"
                : "\(stem) (\(index)).\(ext)"
            candidate = directory.appendingPathComponent(name)
            index += 1
        }
        return candidate
    }

    private nonisolated static func stageForManualPick(
        sourceURL: URL,
        displayName: String,
        in directory: URL
    ) -> URL? {
        let fm = FileManager.default
        ensureManualPickDirectory(directory)
        pruneStagedCopies(in: directory)
        if Task.isCancelled { return nil }
        // A staged copy duplicates the file (up to 256MB); refuse
        // when it cannot fit instead of failing mid-copy.
        if let size = (try? sourceURL.resourceValues(
            forKeys: [.fileSizeKey]
        ))?.fileSize,
           !hasAvailableSpace(forBytes: Int64(size), at: directory) {
            return nil
        }
        let destination = uniqueStageDestination(
            displayName: displayName,
            in: directory
        )
        // Chunked copy with cancellation polling: copyItem of
        // a 256MB file could not be cancelled at all, so a
        // dismissed page still paid the whole staging copy.
        // Partial copies are removed on cancel/failure.
        guard fm.createFile(atPath: destination.path, contents: nil),
              let reader = try? FileHandle(forReadingFrom: sourceURL),
              let writer = try? FileHandle(forWritingTo: destination)
        else {
            try? fm.removeItem(at: destination)
            return nil
        }
        var copied: Int64 = 0
        var ok = true
        do {
            while true {
                if Task.isCancelled { ok = false; break }
                let chunk = try reader.read(upToCount: 1 << 20) ?? Data()
                if chunk.isEmpty { break }
                copied += Int64(chunk.count)
                guard copied <= maxFileSize else { ok = false; break }
                try writer.write(contentsOf: chunk)
            }
            if ok, Task.isCancelled { ok = false }
        } catch {
            ok = false
        }
        try? reader.close()
        try? writer.close()
        guard ok else {
            try? fm.removeItem(at: destination)
            return nil
        }
        excludeFromBackup(destination)
        syncDirectoryBestEffort(directory)
        return destination
    }

    // MARK: .musespace.zip export / import

    /// Exports the whole space as `<name>.musespace.zip`
    /// (manifest.json + files/…), staged for the share sheet.
    ///
    /// Export is gated here, not just in the UI: the acting account
    /// must be bound (`canUse`), except for an orphaned space whose
    /// bound accounts are all deleted, where export is the recovery
    /// path. A locked space exports nothing, whoever asks.
    /// Why an export produced nothing. Export used to collapse
    /// every refusal (locked, degraded, oversized, missing file,
    /// disk full) into a silent nil the UI reported as a generic
    /// save failure; the cases are distinct user actions.
    enum ExportError: Error, Equatable, Sendable {
        case cancelled
        case notAllowed
        case degraded
        case tooLarge
        case insufficientDisk
        case missingFile
        case saveFailed
    }

    /// Streaming up to 512MB of files into the staged ZIP runs
    /// in a detached task instead of blocking the main thread
    /// (the old synchronous wrapper had no callers and is
    /// gone). Only the cheap snapshot of space/entries/paths
    /// happens on the main actor; everything handed over is a
    /// Sendable value.
    func exportSpaceZipAsync(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<URL, ExportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await exportSpaceZipImpl(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs
        )
        releaseMutationLock(token)
        return result
    }

    private func exportSpaceZipImpl(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<URL, ExportError> {
        let job: ExportJob
        switch exportJob(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs
        ) {
        case .success(let value):
            job = value
        case .failure(let error):
            return .failure(error)
        }
        if Task.isCancelled { return .failure(.cancelled) }
        let result = await Self.runCancellableDetached {
            Self.buildExportZip(job)
        }
        if Task.isCancelled {
            if case .success(let url) = result {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            return .failure(.cancelled)
        }
        // Deleted while the archive was streaming: do not hand
        // back a staged copy of a space the user just deleted
        // as a successful export.
        if case .success(let url) = result {
            // Binding rechecked after the build, not only at
            // snapshot time.
            let access = accessLevel(
                spaceID: spaceID,
                actingAccountID: actingAccountID,
                liveAccountIDs: liveAccountIDs()
            )
            if access == .locked || access == .missing {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: url)
                }
                return .failure(.notAllowed)
            }
        }
        return result
    }

    private struct ExportJob: Sendable {
        var space: SharedSpace
        var files: [EntryFile]
        var manualPickDirectory: URL
    }

    private func exportJob(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) -> Result<ExportJob, ExportError> {
        // Locked (a bound account exists but is not acting) and
        // missing spaces export nothing; usable and orphaned
        // (recovery) spaces may export.
        switch accessLevel(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs()
        ) {
        case .usable, .orphaned:
            break
        case .locked, .missing:
            return .failure(.notAllowed)
        }
        guard let space = space(id: spaceID) else {
            return .failure(.notAllowed)
        }
        // A degraded space's entry list is unknown, not empty:
        // exporting it would stage a complete-looking archive
        // with none of the files. Refuse while degraded; the
        // manifest is preserved untouched for recovery and
        // ordinary mutations are blocked (see `persistManifest`).
        guard !degradedSpaceIDs.contains(spaceID) else {
            return .failure(.degraded)
        }
        let spaceEntries = entries(for: spaceID)
        // Export cap (matches the import cap, so an export always
        // re-imports); oversized spaces export via per-file
        // sharing instead.
        guard spaceEntries.allSatisfy({ $0.size >= 0 }),
              spaceEntries.reduce(Int64(0), { $0 + $1.size }) <= 512 * 1024 * 1024 else {
            return .failure(.tooLarge)
        }
        return .success(ExportJob(
            space: space,
            files: spaceEntries.map {
                EntryFile(entry: $0, url: fileURL(spaceID: spaceID, entry: $0))
            },
            manualPickDirectory: manualPickDirectory
        ))
    }

    /// Builds the export by streaming each file straight into the
    /// staged ZIP on disk. The old path held every file's bytes in
    /// a `[Data]` (up to 512MB), assembled a second whole-archive
    /// `Data` of the same size, then wrote that out -- over 1GB
    /// resident at the cap. Here the only bytes in memory are the
    /// manifest (capped at 8MB), the central directory, and one
    /// 1MB copy chunk. The archive is written under a temp name
    /// and renamed to its staged name only once complete, so a
    /// failed export never leaves a partial archive where the
    /// user could pick it up.
    private nonisolated static func buildExportZip(
        _ job: ExportJob
    ) -> Result<URL, ExportError> {
        if Task.isCancelled { return .failure(.cancelled) }
        let space = job.space
        // All-or-nothing: every entry in the space must land in the
        // archive at its recorded size, under a path no sibling
        // shares, or the export fails outright. A partial archive
        // under a complete-looking manifest is never staged.
        let exportCap: Int64 = 512 * 1024 * 1024
        var fileEntries: [(path: String, url: URL, size: Int64)] = []
        fileEntries.reserveCapacity(job.files.count)
        var manifestEntries: [[String: Any]] = []
        manifestEntries.reserveCapacity(job.files.count)
        var usedNames: Set<String> = []
        usedNames.reserveCapacity(job.files.count)
        var total: Int64 = 0
        for file in job.files {
            if Task.isCancelled { return .failure(.cancelled) }
            // Pre-check the on-disk size against the recorded size
            // and the remaining export cap before streaming, so a
            // replaced/oversized file fails the export up front;
            // the writer re-counts the bytes it actually copies
            // and aborts if the file changes size mid-stream.
            guard file.entry.size >= 0,
                  file.entry.size <= exportCap - total,
                  let attributes = try? FileManager.default
                      .attributesOfItem(atPath: file.url.path),
                  let actualSize = attributes[.size] as? NSNumber,
                  actualSize.int64Value == file.entry.size else {
                return .failure(.missingFile)
            }
            total += file.entry.size
            let path = uniqueZipPath(
                fileName: file.entry.fileName,
                usedNames: &usedNames
            )
            fileEntries.append((path: path, url: file.url, size: file.entry.size))
            manifestEntries.append([
                "id": file.entry.id.uuidString,
                "name": file.entry.fileName,
                "kind": file.entry.kind.rawValue,
                "size": NSNumber(value: file.entry.size),
                "mimeType": file.entry.mimeType,
                "summary": file.entry.summary,
                "sourceAccountName": sanitizedSourceAccountName(file.entry.sourceAccountName),
                "createdAt": ISO8601DateFormatter().string(from: file.entry.createdAt),
                "file": path
            ])
        }
        guard fileEntries.count == job.files.count else {
            return .failure(.missingFile)
        }
        let manifest: [String: Any] = [
            "version": 1,
            "kind": "musespace",
            "space": [
                "name": space.name,
                "colorHex": space.colorHex,
                "createdAt": ISO8601DateFormatter().string(from: space.createdAt)
            ],
            "entries": manifestEntries
        ]
        guard let manifestData = try? JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        ),
        // The import side caps the manifest separately from the
        // 512MB file total; never stage an export whose manifest
        // would exceed that cap and fail to re-import.
        manifestData.count <= 8 * 1024 * 1024 else {
            return .failure(.tooLarge)
        }
        var zipEntries: [(path: String, source: StoredZipSource)] = []
        zipEntries.reserveCapacity(fileEntries.count + 1)
        zipEntries.append((path: "manifest.json", source: .data(manifestData)))
        for file in fileEntries {
            zipEntries.append((
                path: file.path,
                source: .file(file.url, expectedSize: file.size)
            ))
        }
        // Prune before writing so reclaimed staged copies make
        // room for a cap-size archive.
        ensureManualPickDirectory(job.manualPickDirectory)
        pruneStagedCopies(in: job.manualPickDirectory)
        // The staged archive duplicates the whole space (up to
        // 512MB + manifest + headers); check it fits before
        // streaming, not after filling the disk.
        let headerOverhead = Int64(zipEntries.count) * 1024
        guard hasAvailableSpace(
            forBytes: total + Int64(manifestData.count) + headerOverhead,
            at: job.manualPickDirectory
        ) else {
            return .failure(.insufficientDisk)
        }
        let fm = FileManager.default
        let tmp = job.manualPickDirectory
            .appendingPathComponent(".export-\(UUID().uuidString).tmp")
        guard streamStoredZip(entries: zipEntries, to: tmp) else {
            try? fm.removeItem(at: tmp)
            return .failure(
                Task.isCancelled ? .cancelled : .saveFailed
            )
        }
        if Task.isCancelled {
            try? fm.removeItem(at: tmp)
            return .failure(.cancelled)
        }
        excludeFromBackup(tmp)
        // Rename onto a name no earlier staged file holds. The
        // move itself refuses to overwrite, so a name taken by a
        // concurrent export just retries with the next suffix.
        for _ in 0..<8 {
            let destination = uniqueStageDestination(
                displayName: "\(sanitizedFileName(space.name)).musespace.zip",
                in: job.manualPickDirectory
            )
            do {
                try fm.moveItem(at: tmp, to: destination)
                return .success(destination)
            } catch {
                if !fm.fileExists(atPath: tmp.path) {
                    return .failure(.saveFailed)
                }
            }
        }
        try? fm.removeItem(at: tmp)
        return .failure(.saveFailed)
    }

    // MARK: Degraded-space repair / salvage

    enum RepairError: Error, Equatable, Sendable {
        case cancelled
        case notAllowed
        case notDegraded
        case saveFailed
    }

    /// Repairs a degraded space so it becomes usable again
    /// instead of only offering whole-space deletion. The
    /// replacement entry list is salvaged, in order of trust:
    /// the main manifest's still-valid entries whose files
    /// exist, else the backup manifest's, else a rebuild from
    /// scanning `files/` itself. The damaged manifest is not
    /// rotated over the backup during the repair write (the
    /// persist writer archives a strictly-invalid main aside
    /// and preserves `.bak`), and on failure the in-memory
    /// degraded state is restored untouched. Locked spaces
    /// cannot be repaired (files stay hidden); orphaned
    /// spaces can, as recovery. Returns the salvaged count.
    func repairDegradedSpace(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<Int, RepairError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await repairDegradedSpaceImpl(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs
        )
        releaseMutationLock(token)
        return result
    }

    private func repairDegradedSpaceImpl(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<Int, RepairError> {
        switch accessLevel(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs()
        ) {
        case .usable, .orphaned:
            break
        case .locked, .missing:
            return .failure(.notAllowed)
        }
        guard degradedSpaceIDs.contains(spaceID) else {
            return .failure(.notDegraded)
        }
        saveError = nil
        let filesDir = filesDirectory(spaceID)
        let manifestURL = manifestFileURL(spaceID)
        let salvage = await Self.runCancellableDetached {
            Self.salvageEntries(
                spaceID: spaceID,
                filesDirectory: filesDir,
                manifestURL: manifestURL
            )
        }
        if Task.isCancelled { return .failure(.cancelled) }
        // An empty salvage is not a repair: writing it would
        // replace the damaged manifest with an empty index
        // and rotate away the backup that still names the
        // files. Stay degraded, both copies preserved; the
        // user can export salvage / delete the space instead.
        guard !salvage.entries.isEmpty else {
            saveError = "未能恢复任何文件，空间保持损坏状态，备份索引已保留。 / No files could be recovered; the space stays degraded and the backup index is preserved."
            return .failure(.saveFailed)
        }
        let salvaged = salvage.entries
        // Re-validate after the scan: deleted or re-locked
        // meanwhile means no repair write may land.
        guard space(id: spaceID) != nil,
              degradedSpaceIDs.contains(spaceID) else {
            return .failure(.saveFailed)
        }
        switch accessLevel(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs()
        ) {
        case .usable, .orphaned:
            break
        case .locked, .missing:
            return .failure(.notAllowed)
        }
        let oldEntries = entriesBySpace[spaceID]
        entriesBySpace[spaceID] = salvaged
        sortedEntriesCache.removeValue(forKey: spaceID)
        guard await persistManifest(
            spaceID: spaceID, allowDegradedRepair: true
        ) else {
            entriesBySpace[spaceID] = oldEntries
            sortedEntriesCache.removeValue(forKey: spaceID)
            return .failure(
                Task.isCancelled ? .cancelled : .saveFailed
            )
        }
        degradedSpaceIDs.remove(spaceID)
        if salvage.droppedCount > 0 {
            // Partial salvage is never silent.
            saveError = "已恢复 \(salvaged.count) 个文件，\(salvage.droppedCount) 个未能恢复。 / Recovered \(salvaged.count) files; \(salvage.droppedCount) could not be recovered."
        }
        return .success(salvaged.count)
    }

    /// Exports a salvage `.musespace.zip` for a degraded space
    /// without mutating it: entries are salvaged exactly as
    /// repair would (manifest, backup, or `files/` scan), so
    /// the user can rescue the bytes even if they do not want
    /// the index rebuilt in place. Re-importing the archive
    /// creates a fresh space with a new binding.
    func exportDegradedSalvageZipAsync(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<URL, ExportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await exportDegradedSalvageImpl(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs
        )
        releaseMutationLock(token)
        return result
    }

    private func exportDegradedSalvageImpl(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<URL, ExportError> {
        switch accessLevel(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs()
        ) {
        case .usable, .orphaned:
            break
        case .locked, .missing:
            return .failure(.notAllowed)
        }
        guard let space = space(id: spaceID) else {
            return .failure(.notAllowed)
        }
        // Salvage export is only for degraded spaces: on a
        // healthy space it bypassed the degraded/export
        // guards and could ship a filtered subset as if it
        // were the whole space.
        guard degradedSpaceIDs.contains(spaceID) else {
            return .failure(.degraded)
        }
        saveError = nil
        let filesDir = filesDirectory(spaceID)
        let manifestURL = manifestFileURL(spaceID)
        let salvage = await Self.runCancellableDetached {
            Self.salvageEntries(
                spaceID: spaceID,
                filesDirectory: filesDir,
                manifestURL: manifestURL
            )
        }
        if Task.isCancelled { return .failure(.cancelled) }
        guard !salvage.entries.isEmpty else {
            saveError = "未能恢复任何文件，未导出空包，备份索引已保留。 / No files could be recovered; no empty bundle was exported and the backup index is preserved."
            return .failure(.degraded)
        }
        let salvaged = salvage.entries
        // Fresh authorization after the scan, not only at
        // snapshot time (account deleted / space re-locked /
        // repaired meanwhile).
        guard self.space(id: spaceID) != nil,
              degradedSpaceIDs.contains(spaceID) else {
            return .failure(.notAllowed)
        }
        switch accessLevel(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs()
        ) {
        case .usable, .orphaned:
            break
        case .locked, .missing:
            return .failure(.notAllowed)
        }
        let job = ExportJob(
            space: space,
            files: salvaged.map {
                EntryFile(
                    entry: $0,
                    url: filesDir.appendingPathComponent(
                        ($0.storedFileName as NSString)
                            .lastPathComponent
                    )
                )
            },
            manualPickDirectory: manualPickDirectory
        )
        let result = await Self.runCancellableDetached {
            Self.buildExportZip(job)
        }
        if Task.isCancelled {
            if case .success(let url) = result {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            return .failure(.cancelled)
        }
        if case .success(let url) = result {
            let access = accessLevel(
                spaceID: spaceID,
                actingAccountID: actingAccountID,
                liveAccountIDs: liveAccountIDs()
            )
            if access == .locked || access == .missing {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: url)
                }
                return .failure(.notAllowed)
            }
            if salvage.droppedCount > 0 {
                saveError = "已导出 \(salvaged.count) 个恢复文件，\(salvage.droppedCount) 个未能恢复。 / Exported \(salvaged.count) recovered files; \(salvage.droppedCount) could not be recovered."
            }
        }
        return result
    }

    /// Salvage outcome: recovered entries plus how many
    /// candidate entries/files were dropped (invalid,
    /// missing, over the count/total caps, unreadable), so
    /// a partial recovery is reported, never silent.
    private struct SalvageResult: Sendable {
        var entries: [SharedFileEntry] = []
        var droppedCount = 0
    }

    /// Salvages an entry list for a degraded space. Runs off
    /// the main actor; polls cancellation while scanning.
    /// Trust order: main manifest, backup manifest, then a
    /// raw `files/` scan -- but a manifest that decodes yet
    /// yields nothing usable no longer wins over the backup
    /// or the scan (that empty result used to be written
    /// back as a successful repair, discarding the backup
    /// index). Count (500) and total-bytes (512MB) caps
    /// apply to every source; excess is counted as dropped.
    private nonisolated static func salvageEntries(
        spaceID: UUID,
        filesDirectory: URL,
        manifestURL: URL
    ) -> SalvageResult {
        let fm = FileManager.default
        var scanDropped = 0
        var onDisk: [String: (url: URL, size: Int64, modified: Date)] = [:]
        if let names = try? fm.contentsOfDirectory(
            atPath: filesDirectory.path
        ) {
            // Bounded scan: a directory with unbounded debris
            // must not make salvage itself unbounded.
            let sorted = names.sorted()
            if sorted.count > 5_000 {
                scanDropped += sorted.count - 5_000
            }
            for name in sorted.prefix(5_000) {
                if Task.isCancelled { return SalvageResult() }
                if name.hasPrefix(".") { continue }
                let url = filesDirectory.appendingPathComponent(name)
                let attributes = try? fm.attributesOfItem(
                    atPath: url.path
                )
                guard (attributes?[.type] as? FileAttributeType)
                        == .typeRegular,
                      let size = (attributes?[.size] as? NSNumber)?
                        .int64Value,
                      size >= 0, size <= maxFileSize else {
                    scanDropped += 1
                    continue
                }
                let modified = (attributes?[.modificationDate]
                    as? Date) ?? .distantPast
                let key = name.lowercased()
                if onDisk[key] != nil {
                    scanDropped += 1
                }
                onDisk[key] = (url, size, modified)
            }
        }
        func manifestEntries(
            _ url: URL
        ) -> SalvageResult? {
            let size = (try? fm.attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber
            guard let size, size.intValue <= 16 * 1024 * 1024,
                  let data = try? Data(contentsOf: url),
                  data.count <= 16 * 1024 * 1024 else {
                return nil
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let manifest = try? decoder.decode(
                SharedSpaceManifestFile.self, from: data
            ), manifest.version == 1,
               manifest.spaceID == spaceID else {
                return nil
            }
            var result = SalvageResult()
            var seenIDs: Set<UUID> = []
            var seenStored: Set<String> = []
            var total: Int64 = 0
            for (index, entry) in manifest.entries.enumerated() {
                if Task.isCancelled { return SalvageResult() }
                if index >= 5_000 {
                    result.droppedCount += manifest.entries.count - index
                    break
                }
                guard !entry.fileName.isEmpty,
                      entry.fileName.count <= 255,
                      entry.storedFileName
                        == (entry.storedFileName as NSString)
                            .lastPathComponent,
                      !entry.storedFileName.contains("/"),
                      !entry.storedFileName.contains("\\"),
                      entry.summary.count <= 500,
                      entry.mimeType.count <= 128,
                      seenIDs.insert(entry.id).inserted,
                      seenStored.insert(
                          entry.storedFileName.lowercased()
                      ).inserted,
                      let file = onDisk[
                          entry.storedFileName.lowercased()
                      ] else {
                    result.droppedCount += 1
                    continue
                }
                guard result.entries.count < maxEntriesPerSpace,
                      file.size <= maxTotalBytesPerSpace - total else {
                    result.droppedCount += 1
                    continue
                }
                var entry = entry
                // Trust the bytes on disk for size, not the
                // damaged manifest's claim.
                entry.size = file.size
                total += file.size
                result.entries.append(entry)
            }
            return result
        }
        if let main = manifestEntries(manifestURL),
           !main.entries.isEmpty {
            return main
        }
        if Task.isCancelled { return SalvageResult() }
        if let backup = manifestEntries(
            manifestURL.appendingPathExtension("bak")
        ), !backup.entries.isEmpty {
            return backup
        }
        // Neither manifest yields a usable entry: rebuild
        // from files/ itself. Stored names are UUID-based,
        // so display names are unlovely but the bytes are
        // rescued and renameable.
        let scanned = onDisk.values.sorted {
            $0.modified < $1.modified
        }
        var result = SalvageResult(droppedCount: scanDropped)
        result.entries.reserveCapacity(
            min(scanned.count, maxEntriesPerSpace)
        )
        var total: Int64 = 0
        for file in scanned {
            if Task.isCancelled { return SalvageResult() }
            guard result.entries.count < maxEntriesPerSpace,
                  file.size <= maxTotalBytesPerSpace - total else {
                result.droppedCount += 1
                continue
            }
            total += file.size
            let storedName = file.url.lastPathComponent
            let stem = (storedName as NSString).deletingPathExtension
            let mime = mimeType(forFileName: storedName)
            let kind = SharedFileKind.detect(
                fileName: storedName, mimeType: mime
            )
            result.entries.append(SharedFileEntry(
                id: UUID(uuidString: stem) ?? UUID(),
                fileName: storedName,
                storedFileName: storedName,
                size: file.size,
                kind: kind,
                mimeType: mime,
                summary: textSummary(fileURL: file.url, kind: kind),
                sourceAccountID: nil,
                sourceAccountName: nil,
                createdAt: file.modified
            ))
        }
        return result
    }

    /// One entry of a streamed stored ZIP: small in-memory bytes
    /// (the manifest) or a file copied in chunks at its recorded
    /// size.
    private enum StoredZipSource {
        case data(Data)
        case file(URL, expectedSize: Int64)
    }

    /// Writes a stored (uncompressed) ZIP directly to `destination`
    /// without holding the archive -- or any file entry -- in
    /// memory. Byte-for-byte the same format `ZipArchive` writes
    /// (fixed DOS date, UTF-8 name flag, central directory), so
    /// existing importers read it unchanged; `ZipArchive`'s writer
    /// takes whole-archive `Data` and cannot stream. Each file's
    /// CRC is computed incrementally while its bytes are copied
    /// and patched into the local header afterwards (the staged
    /// file is seekable), so files are read exactly once. Returns
    /// false on any failure or size mismatch; the caller deletes
    /// the partial file. No fsync: this is a staged share-sheet
    /// copy, as with the old staging write, not committed data.
    private nonisolated static func streamStoredZip(
        entries: [(path: String, source: StoredZipSource)],
        to destination: URL
    ) -> Bool {
        guard entries.count <= 1000 else { return false }
        var seenPaths: Set<String> = []
        seenPaths.reserveCapacity(entries.count)
        for entry in entries {
            // Same duplicate-path refusal as ZipArchive's writer:
            // readers must never silently pick one entry's bytes
            // for another's name.
            guard seenPaths.insert(
                entry.path.lowercased().precomposedStringWithCanonicalMapping
            ).inserted else {
                return false
            }
        }
        let fm = FileManager.default
        guard fm.createFile(atPath: destination.path, contents: nil),
              let writer = try? FileHandle(forWritingTo: destination) else {
            return false
        }
        defer { try? writer.close() }
        // Fixed DOS date/time (2026-01-01), matching ZipArchive.
        let dosTime: UInt16 = 0
        let dosDate: UInt16 = UInt16(((2026 - 1980) << 9) | (1 << 5) | 1)
        var central = Data()
        central.reserveCapacity(entries.count * 96)
        var offset: Int64 = 0
        do {
            for entry in entries {
                if Task.isCancelled { return false }
                let nameBytes = [UInt8](entry.path.utf8)
                let size: Int64
                switch entry.source {
                case .data(let data):
                    size = Int64(data.count)
                case .file(_, let expectedSize):
                    size = expectedSize
                }
                guard !nameBytes.isEmpty, nameBytes.count <= 512,
                      size >= 0, size <= 512 * 1024 * 1024,
                      offset <= Int64(UInt32.max) - 30
                          - Int64(nameBytes.count) - size else {
                    return false
                }
                let localOffset = offset
                var header = Data()
                header.reserveCapacity(30 + nameBytes.count)
                appendUInt32(&header, 0x0403_4B50) // local file header
                appendUInt16(&header, 20)          // version needed
                appendUInt16(&header, 0x0800)      // UTF-8 filename flag
                appendUInt16(&header, 0)           // stored
                appendUInt16(&header, dosTime)
                appendUInt16(&header, dosDate)
                appendUInt32(&header, 0)           // CRC, patched below
                appendUInt32(&header, UInt32(size))
                appendUInt32(&header, UInt32(size))
                appendUInt16(&header, UInt16(nameBytes.count))
                appendUInt16(&header, 0)           // extra length
                header.append(contentsOf: nameBytes)
                try writer.write(contentsOf: header)
                offset += Int64(header.count)

                var crc: UInt32 = 0xFFFF_FFFF
                switch entry.source {
                case .data(let data):
                    crc = crc32Update(crc, data)
                    if !data.isEmpty {
                        try writer.write(contentsOf: data)
                    }
                    offset += Int64(data.count)
                case .file(let url, let expectedSize):
                    guard let reader = try? FileHandle(forReadingFrom: url) else {
                        return false
                    }
                    var copied: Int64 = 0
                    do {
                        while true {
                            if Task.isCancelled {
                                try? reader.close()
                                return false
                            }
                            let chunk = try reader.read(upToCount: 1 << 20) ?? Data()
                            if chunk.isEmpty { break }
                            copied += Int64(chunk.count)
                            guard copied <= expectedSize else {
                                try? reader.close()
                                return false
                            }
                            crc = crc32Update(crc, chunk)
                            try writer.write(contentsOf: chunk)
                        }
                    } catch {
                        try? reader.close()
                        throw error
                    }
                    try? reader.close()
                    guard copied == expectedSize else { return false }
                    offset += copied
                }
                crc ^= 0xFFFF_FFFF
                // Patch the CRC into the local header, then return
                // to the end of the entry data.
                var crcBytes = Data()
                crcBytes.reserveCapacity(4)
                appendUInt32(&crcBytes, crc)
                try writer.seek(toOffset: UInt64(localOffset + 14))
                try writer.write(contentsOf: crcBytes)
                try writer.seek(toOffset: UInt64(offset))

                appendUInt32(&central, 0x0201_4B50) // central directory
                appendUInt16(&central, 20)          // version made by
                appendUInt16(&central, 20)          // version needed
                appendUInt16(&central, 0x0800)
                appendUInt16(&central, 0)
                appendUInt16(&central, dosTime)
                appendUInt16(&central, dosDate)
                appendUInt32(&central, crc)
                appendUInt32(&central, UInt32(size))
                appendUInt32(&central, UInt32(size))
                appendUInt16(&central, UInt16(nameBytes.count))
                appendUInt16(&central, 0) // extra
                appendUInt16(&central, 0) // comment
                appendUInt16(&central, 0) // disk number
                appendUInt16(&central, 0) // internal attributes
                appendUInt32(&central, 0) // external attributes
                appendUInt32(&central, UInt32(localOffset))
                central.append(contentsOf: nameBytes)
            }
            let centralOffset = offset
            guard centralOffset <= Int64(UInt32.max) - Int64(central.count) - 22 else {
                return false
            }
            try writer.write(contentsOf: central)
            var end = Data()
            end.reserveCapacity(22)
            appendUInt32(&end, 0x0605_4B50) // end of central directory
            appendUInt16(&end, 0)
            appendUInt16(&end, 0)
            appendUInt16(&end, UInt16(entries.count))
            appendUInt16(&end, UInt16(entries.count))
            appendUInt32(&end, UInt32(central.count))
            appendUInt32(&end, UInt32(centralOffset))
            appendUInt16(&end, 0) // comment length
            try writer.write(contentsOf: end)
        } catch {
            return false
        }
        return true
    }

    // CRC-32 (IEEE), incremental so streamed entries never need
    // their bytes held whole. Delegates to ZipArchive's
    // slicing-by-8 implementation (the local copy was a per-byte
    // loop over up to 512MB of export data).
    private nonisolated static func crc32Update(
        _ crc: UInt32,
        _ data: Data
    ) -> UInt32 {
        ZipArchive.crc32Update(crc, data)
    }

    private nonisolated static func appendUInt16(
        _ data: inout Data,
        _ value: UInt16
    ) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private nonisolated static func appendUInt32(
        _ data: inout Data,
        _ value: UInt32
    ) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    /// A parsed .musespace.zip waiting for the user to choose the new
    /// binding (import always re-locks binding per this selection and
    /// remaps every entry ID). File bytes are spilled to staging
    /// files under `stagingDirectory`, never held as `[Data]`: at
    /// the 512MB cap the old pending value pinned half a gigabyte
    /// for as long as the binding sheet was up. Whoever drops a
    /// pending import without committing it must call
    /// `discardStaging()`; a successful commit discards it itself,
    /// a failed commit keeps it so the user can retry.
    struct PendingSpaceImport {
        var suggestedName: String
        var colorHex: String
        var files: [(displayName: String, url: URL, size: Int64, summary: String, sourceAccountName: String?)]
        var stagingDirectory: URL

        func discardStaging() {
            // Up to 512MB of spilled files: deleting them on the
            // caller's (main) actor froze the sheet dismissal.
            // Staging directories are UUID-unique, so finishing
            // in the background cannot touch a newer import.
            let directory = stagingDirectory
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    enum SpaceImportError: Error, Equatable, Sendable {
        case cancelled
        case invalidArchive
        case tooLarge
        case missingFiles
        case saveFailed
        case insufficientDisk
    }

    /// Root for per-import staging directories (archive copy plus
    /// spilled entry files). Under the temporary directory, so the
    /// system reclaims it if the app dies mid-import; stale
    /// directories are also pruned at launch.
    private nonisolated static var importStagingRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedSpaceImportStaging", isDirectory: true)
    }

    /// Deletes import staging directories older than an hour. A
    /// pending import cannot outlive the process (its sheet is
    /// gone after relaunch), so anything that old is orphaned.
    private nonisolated static func pruneImportStaging() {
        let fm = FileManager.default
        let root = importStagingRoot
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else {
            return
        }
        // A pending import cannot outlive its process, and
        // this prune only runs at launch: an hour-old staging
        // tree is crash debris, while a fresh one may belong
        // to an import started since launch.
        let cutoff = Date().addingTimeInterval(-60 * 60)
        for name in names {
            // Only our UUID staging directories; anything else
            // in the shared temp root is not ours to delete.
            guard UUID(uuidString: name) != nil else { continue }
            let url = root.appendingPathComponent(name)
            // Subtree activity, not just the staging root's
            // mtime: extraction writes into files/, which does
            // not touch the root, so the old check could prune
            // a staging tree whose contents were still fresh.
            // Identity + staleness are re-validated immediately
            // before removal (age-gate race).
            guard directoryIsStale(url, cutoff: cutoff) else {
                continue
            }
            let identity = fileIdentity(of: url)
            guard identity != nil,
                  fileIdentity(of: url) == identity,
                  directoryIsStale(url, cutoff: cutoff) else {
                continue
            }
            try? fm.removeItem(at: url)
        }
    }

    /// Streams `source` to `destination` in 1MB chunks, refusing
    /// anything over `limit` bytes without ever holding the file
    /// in memory. The size pre-check rejects known-oversized
    /// files before copying; the running count covers files whose
    /// size cannot be determined up front. Returns bytes copied.
    /// An unreadable source is `.invalidArchive`; a staging write
    /// failure is `.saveFailed`.
    private nonisolated static func copyBoundedFile(
        from source: URL,
        to destination: URL,
        limit: Int
    ) -> Result<Int64, SpaceImportError> {
        if let size = (try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > limit {
            return .failure(.tooLarge)
        }
        let fm = FileManager.default
        guard let reader = try? FileHandle(forReadingFrom: source) else {
            return .failure(.invalidArchive)
        }
        defer { try? reader.close() }
        guard fm.createFile(atPath: destination.path, contents: nil),
              let writer = try? FileHandle(forWritingTo: destination) else {
            return .failure(.saveFailed)
        }
        defer { try? writer.close() }
        var total: Int64 = 0
        while true {
            if Task.isCancelled { return .failure(.cancelled) }
            let chunk: Data?
            do {
                chunk = try reader.read(
                    upToCount: min(1 << 20, limit + 1 - Int(total))
                )
            } catch {
                return .failure(.invalidArchive)
            }
            guard let chunk, !chunk.isEmpty else { break }
            total += Int64(chunk.count)
            if total > Int64(limit) {
                return .failure(.tooLarge)
            }
            do {
                try writer.write(contentsOf: chunk)
            } catch {
                return .failure(.saveFailed)
            }
        }
        return .success(total)
    }

    /// Parses and validates an archive without committing anything.
    /// Safety limits: entries ≤500, single ≤256MB, file total
    /// ≤512MB plus a manifest ≤8MB counted separately. The manifest
    /// cap is enforced *during* extraction (declared size checked
    /// from the header, produced bytes aborted past 8MB while
    /// inflating), and every entry streams chunk-by-chunk to a
    /// staging file, so peak memory is one chunk at any archive
    /// size. Zip-slip rejected, referenced files must all be
    /// present, no two manifest entries may resolve to the same
    /// archive file, unreferenced payload files are rejected
    /// instead of silently dropped, and a declared manifest size
    /// must match the actual bytes.
    ///
    /// Disk: the picked file is stream-copied to staging (bounded,
    /// chunked), extracted beside it, and only then is the archive
    /// copy deleted -- peak is archive + extracted (over 1GB at
    /// the caps), so each stage prechecks available space and
    /// fails with `.insufficientDisk` before writing.
    nonisolated static func parseSpaceArchive(url: URL) -> Result<PendingSpaceImport, SpaceImportError> {
        if Task.isCancelled { return .failure(.cancelled) }
        let fm = FileManager.default
        let staging = importStagingRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let filesDirectory = staging
            .appendingPathComponent("files", isDirectory: true)
        do {
            try fm.createDirectory(
                at: filesDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            return .failure(.saveFailed)
        }
        var keepStaging = false
        defer {
            if !keepStaging {
                // Up to ~1GB of staging: deleting it inline
                // delayed the failure/cancel result by the
                // whole unlink. UUID-unique directory, so
                // finishing in the background is safe; launch
                // pruning is the backstop.
                let directory = staging
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
        }
        // Stage 1: copy the picked archive into staging (the
        // mapping below must be of our own copy: no other app can
        // truncate it under the mapping). Precheck its size --
        // or the input cap when the size is unknown -- first.
        let pickedSize = (try? url.resourceValues(
            forKeys: [.fileSizeKey]
        ))?.fileSize
        if let pickedSize, pickedSize > ZipArchive.maxInputSize {
            return .failure(.tooLarge)
        }
        guard hasAvailableSpace(
            forBytes: Int64(pickedSize ?? ZipArchive.maxInputSize),
            at: staging
        ) else {
            return .failure(.insufficientDisk)
        }
        let archiveURL = staging.appendingPathComponent("archive.zip")
        switch copyBoundedFile(
            from: url, to: archiveURL, limit: ZipArchive.maxInputSize
        ) {
        case .success(let copied):
            guard copied > 0 else { return .failure(.invalidArchive) }
        case .failure(let error):
            return .failure(error)
        }
        // Stage 2: header-only inspection of the mapped copy.
        // Chooses the manifest and totals the declared extracted
        // size before a single byte is inflated, so the manifest
        // cap and the extraction disk precheck use real numbers.
        let manifestCap = 8 * 1024 * 1024
        let fileTotalCap: Int64 = 512 * 1024 * 1024
        var limits = ZipArchive.ReadLimits()
        limits.maxTotalSize = Int(fileTotalCap) + manifestCap
        let extracted: [ZipArchive.ExtractedEntry]
        let manifestPath: String
        do {
            guard let data = try? Data(
                contentsOf: archiveURL, options: [.mappedIfSafe]
            ) else {
                return .failure(.invalidArchive)
            }
            let infos: [ZipArchive.EntryInfo]
            switch ZipArchive.inspect(data: data, limits: limits) {
            case .success(let value):
                infos = value
            case .failure(.cancelled):
                return .failure(.cancelled)
            case .failure(.tooLarge):
                return .failure(.tooLarge)
            case .failure(.invalid), .failure(.ioFailed):
                return .failure(.invalidArchive)
            }
            // Exactly one manifest: the root `manifest.json` when
            // present, otherwise a single nested one (legacy
            // bundles wrap everything in a folder). A payload file
            // that merely shares the name (`files/manifest.json`)
            // stays a payload when the root manifest exists; two
            // nested candidates with no root one are ambiguous.
            if infos.contains(where: { $0.path == "manifest.json" }) {
                manifestPath = "manifest.json"
            } else {
                let candidates = infos.filter {
                    ($0.path as NSString).lastPathComponent == "manifest.json"
                }
                guard candidates.count == 1, let only = candidates.first else {
                    return .failure(.invalidArchive)
                }
                manifestPath = only.path
            }
            var declaredFileTotal: Int64 = 0
            for info in infos {
                if info.path == manifestPath {
                    guard info.uncompressedSize <= manifestCap else {
                        return .failure(.tooLarge)
                    }
                } else {
                    // Single-file cap reported from the header,
                    // before extraction: previously a >256MB
                    // entry was only refused at commit time,
                    // after copying it through staging and into
                    // the new space.
                    guard Int64(info.uncompressedSize)
                            <= maxFileSize else {
                        return .failure(.tooLarge)
                    }
                    declaredFileTotal += Int64(info.uncompressedSize)
                }
            }
            guard declaredFileTotal <= fileTotalCap else {
                return .failure(.tooLarge)
            }
            guard hasAvailableSpace(
                forBytes: declaredFileTotal + Int64(manifestCap),
                at: staging
            ) else {
                return .failure(.insufficientDisk)
            }
            // Stage 3: stream every entry to its staging file. The
            // manifest's 8MB cap is enforced on produced bytes
            // while inflating, not after materializing it.
            switch ZipArchive.extract(
                data: data,
                limits: limits,
                to: filesDirectory,
                entrySizeLimit: { path in
                    // Produced-bytes cap per entry too, so a
                    // header that understates its size aborts
                    // during extraction, not at commit.
                    path == manifestPath
                        ? manifestCap : Int(maxFileSize)
                }
            ) {
            case .success(let value):
                extracted = value
            case .failure(.cancelled):
                return .failure(.cancelled)
            case .failure(.tooLarge):
                return .failure(.tooLarge)
            case .failure(.ioFailed):
                return .failure(.saveFailed)
            case .failure(.invalid):
                return .failure(.invalidArchive)
            }
        }
        if Task.isCancelled { return .failure(.cancelled) }
        // The archive copy has served its purpose (mapping released
        // with `data` above); only the spilled files stay until
        // commit or discard. Deleting it now halves the staging
        // footprint while the binding sheet is up; backgrounded
        // so a 560MB unlink does not delay the sheet.
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: archiveURL)
        }

        var spilled: [String: (url: URL, size: Int64)] = [:]
        var manifestURL: URL?
        for entry in extracted {
            if entry.path == manifestPath {
                manifestURL = entry.url
            } else {
                spilled[entry.path] = (entry.url, Int64(entry.size))
            }
        }
        guard let manifestURL,
              let manifestData = ZipArchive.readBounded(
                  url: manifestURL, limit: manifestCap
              ),
              let root = try? JSONSerialization.jsonObject(
                  with: manifestData
              ) as? [String: Any]
        else {
            return .failure(.invalidArchive)
        }
        // Manifest semantic validation: fields that are present
        // must mean what our exporter writes. A version/kind from
        // a newer format, a non-array entry list, or wrongly-typed
        // fields are rejected instead of being silently defaulted
        // into an empty or mis-bound space.
        if let version = root["version"] {
            guard let number = version as? NSNumber,
                  CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID(),
                  number.intValue == 1,
                  number.doubleValue == 1 else {
                return .failure(.invalidArchive)
            }
        }
        if let kind = root["kind"], (kind as? String) != "musespace" {
            return .failure(.invalidArchive)
        }
        let rawEntries: [[String: Any]]
        if let raw = root["entries"] ?? root["items"] ?? root["files"] {
            guard let list = raw as? [Any] else {
                return .failure(.invalidArchive)
            }
            var parsed: [[String: Any]] = []
            parsed.reserveCapacity(list.count)
            for element in list {
                guard let entry = element as? [String: Any] else {
                    return .failure(.invalidArchive)
                }
                parsed.append(entry)
            }
            rawEntries = parsed
        } else {
            return .failure(.invalidArchive)
        }
        guard rawEntries.count <= maxEntriesPerSpace else {
            return .failure(.tooLarge)
        }
        let spaceObject: [String: Any]?
        if let rawSpace = root["space"] {
            guard let object = rawSpace as? [String: Any] else {
                return .failure(.invalidArchive)
            }
            spaceObject = object
        } else {
            spaceObject = nil
        }
        if let rawName = spaceObject?["name"] ?? root["name"],
           !(rawName is String) {
            return .failure(.invalidArchive)
        }
        let rawSuggestedName = (spaceObject?["name"] as? String)
            ?? (root["name"] as? String)
            ?? "Shared Space"
        let suggestedName = rawSuggestedName
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map { Character($0) }
            .reduce(into: "") { $0.append($1) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let colorHex = sanitizedColorHex(spaceObject?["colorHex"] as? String)

        // Validate and resolve every manifest entry before
        // committing to any of them, so an invalid archive
        // imports nothing.
        var resolved: [(displayName: String, path: String, summary: String, sourceAccountName: String?)] = []
        resolved.reserveCapacity(rawEntries.count)
        var resolvedPaths: Set<String> = []
        resolvedPaths.reserveCapacity(rawEntries.count)
        for raw in rawEntries {
            if Task.isCancelled { return .failure(.cancelled) }
            guard let name = raw["name"] as? String
                    ?? raw["title"] as? String,
                  let filePath = raw["file"] as? String
                    ?? raw["path"] as? String,
                  !name.isEmpty, !filePath.isEmpty,
                  !filePath.contains(".."), !filePath.hasPrefix("/"),
                  !filePath.contains("\\") else {
                return .failure(.invalidArchive)
            }
            if let summary = raw["summary"], !(summary is String) {
                return .failure(.invalidArchive)
            }
            if let source = raw["sourceAccountName"], !(source is String) {
                return .failure(.invalidArchive)
            }
            // Exact path first. The bare-name fallback (legacy
            // manifests that record just the file name) applies
            // only to bare names — never substitute a same-named
            // file from another directory for a missing path.
            let resolvedPath: String
            if spilled[filePath] != nil {
                resolvedPath = filePath
            } else if (filePath as NSString).lastPathComponent == filePath,
                      spilled["files/\(filePath)"] != nil {
                resolvedPath = "files/\(filePath)"
            } else {
                return .failure(.missingFiles)
            }
            // Two manifest entries resolving to one archive file
            // means one entry's real bytes are missing and the
            // other's would be duplicated under both names.
            guard resolvedPaths.insert(
                resolvedPath.lowercased()
                    .precomposedStringWithCanonicalMapping
            ).inserted,
                  let spilledFile = spilled[resolvedPath] else {
                return .failure(.invalidArchive)
            }
            guard spilledFile.size <= maxFileSize else {
                return .failure(.tooLarge)
            }
            if let declared = raw["size"] {
                guard let declaredSize = declared as? NSNumber,
                      CFGetTypeID(declaredSize as CFTypeRef)
                        != CFBooleanGetTypeID(),
                      declaredSize.doubleValue
                        == declaredSize.doubleValue.rounded(),
                      declaredSize.int64Value >= 0,
                      declaredSize.int64Value == spilledFile.size else {
                    return .failure(.invalidArchive)
                }
            }
            resolved.append((
                displayName: sanitizedFileName(name),
                path: resolvedPath,
                summary: String(((raw["summary"] as? String) ?? "").prefix(500)),
                sourceAccountName: {
                    let sanitized = sanitizedSourceAccountName(
                        raw["sourceAccountName"] as? String
                    )
                    return sanitized.isEmpty ? nil : sanitized
                }()
            ))
        }
        // Payload files the manifest never references would be
        // silently dropped by the import; reject instead, except
        // known bundle metadata. (Our own export contains exactly
        // the manifest plus the referenced files.)
        let metadataNames: Set<String> = [
            "readme_handoff.txt", "readme.txt", ".ds_store"
        ]
        for path in spilled.keys where !resolvedPaths.contains(
            path.lowercased().precomposedStringWithCanonicalMapping
        ) {
            let base = (path as NSString).lastPathComponent.lowercased()
            guard metadataNames.contains(base) else {
                return .failure(.invalidArchive)
            }
        }
        var files: [(displayName: String, url: URL, size: Int64, summary: String, sourceAccountName: String?)] = []
        files.reserveCapacity(resolved.count)
        for (index, item) in resolved.enumerated() {
            guard let spilledFile = spilled[item.path] else {
                return .failure(.invalidArchive)
            }
            let destination = filesDirectory
                .appendingPathComponent("\(index)")
            do {
                try fm.moveItem(at: spilledFile.url, to: destination)
            } catch {
                return .failure(.saveFailed)
            }
            files.append((
                displayName: item.displayName,
                url: destination,
                size: spilledFile.size,
                summary: item.summary,
                sourceAccountName: item.sourceAccountName
            ))
        }
        keepStaging = true
        return .success(PendingSpaceImport(
            suggestedName: String(
                (suggestedName.isEmpty ? "Shared Space" : suggestedName)
                    .prefix(32)
            ),
            colorHex: colorHex,
            files: files,
            stagingDirectory: staging
        ))
    }

    /// A manifest color is only trusted as exactly six hex digits
    /// (the palette format); anything else falls back to the
    /// default instead of being persisted verbatim.
    private nonisolated static func sanitizedColorHex(
        _ raw: String?
    ) -> String {
        guard let raw else { return AccountPalette.colors[4] }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        guard cleaned.count == 6,
              cleaned.allSatisfy({ $0.isHexDigit }) else {
            return AccountPalette.colors[4]
        }
        return cleaned
    }

    /// Commits a parsed import as a brand-new space with the binding
    /// the user just selected. Rolls back completely on failure:
    /// the half-built space is deleted, and the staging files are
    /// kept so the user can retry from the same sheet. Only a
    /// successful commit discards the staging directory.
    func commitSpaceImport(
        _ pending: PendingSpaceImport,
        name: String,
        boundAccounts: [SharedSpace.BoundAccount],
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<SharedSpace, SpaceImportError> {
        guard let token = await acquireMutationLock() else {
            return .failure(.cancelled)
        }
        let result = await commitSpaceImportImpl(
            pending, name: name,
            boundAccounts: boundAccounts,
            liveAccountIDs: liveAccountIDs
        )
        releaseMutationLock(token)
        return result
    }

    private func commitSpaceImportImpl(
        _ pending: PendingSpaceImport,
        name: String,
        boundAccounts: [SharedSpace.BoundAccount],
        liveAccountIDs: @escaping @MainActor () -> Set<UUID>
    ) async -> Result<SharedSpace, SpaceImportError> {
        if Task.isCancelled { return .failure(.cancelled) }
        // Authorization freshness: the binding selection was
        // made when the sheet opened; every bound account
        // must still exist at commit time (and again before
        // success below), or the import would lock the new
        // space to dead accounts.
        let liveAtStart = liveAccountIDs()
        guard !boundAccounts.isEmpty,
              boundAccounts.count <= 50,
              boundAccounts.allSatisfy({
                  liveAtStart.contains($0.id)
              }) else {
            return .failure(.saveFailed)
        }
        // Single-file / count / total caps before creating
        // anything, so an oversized staged file is reported
        // as tooLarge up front instead of after copying it
        // into a half-built space that then rolls back.
        guard pending.files.count <= Self.maxEntriesPerSpace,
              pending.files.allSatisfy({
                  $0.size >= 0 && $0.size <= Self.maxFileSize
              }),
              pending.files.reduce(Int64(0), { $0 + $1.size })
                <= 512 * 1024 * 1024 else {
            return .failure(.tooLarge)
        }
        // Commit copies every staged file into the space while
        // staging is retained for retry: another up-to-512MB.
        // Check it fits before creating anything (volume query
        // off the main actor).
        let commitTotal = pending.files.reduce(Int64(0)) { $0 + $1.size }
        let root = rootDirectory
        let fits = await Task.detached(priority: .userInitiated) {
            SharedSpaceStore.hasAvailableSpace(
                forBytes: commitTotal, at: root
            )
        }.value
        if Task.isCancelled { return .failure(.cancelled) }
        guard fits else {
            return .failure(.insufficientDisk)
        }
        let space: SharedSpace
        switch await createSpaceImpl(
            name: name,
            colorHex: pending.colorHex,
            boundAccounts: boundAccounts
        ) {
        case .created(let created):
            space = created
        case .cancelled:
            return .failure(.cancelled)
        case .failed:
            return .failure(.saveFailed)
        }
        // Each staged file is stream-copied (1MB chunks, fsynced)
        // straight to its destination off the main actor -- the
        // pending import holds no bytes, so commit peak is one
        // chunk regardless of archive size -- and the manifest is
        // persisted once at the end instead of once per file. Any
        // failure still rolls the whole space back via
        // `deleteSpace`. Entry summaries are recomputed from the
        // bytes, as the old temp-file path did, rather than
        // trusting the archive's summary field. The staged size
        // is proven by the copy itself (`entry.size` must equal
        // the validated size below), so no per-file stat runs on
        // the main actor here.
        var imported: [SharedFileEntry] = []
        imported.reserveCapacity(pending.files.count)
        for file in pending.files {
            if Task.isCancelled {
                _ = await deleteSpaceImpl(id: space.id, force: true)
                return .failure(.cancelled)
            }
            let result = await importEntry(
                spaceID: space.id,
                displayName: file.displayName,
                sourceAccount: nil,
                sourceAccountNameOverride: file.sourceAccountName,
                payload: .file(sourceURL: file.url, expectedSize: file.size),
                persistManifestAfter: false
            )
            switch result {
            case .success(let entry) where entry.size == file.size:
                imported.append(entry)
            case .failure(let error):
                // Rollback deletion is forced: it must land
                // even when the commit task was cancelled.
                // Staging is kept so the user can retry from
                // the same sheet (unless the sheet is gone).
                _ = await deleteSpaceImpl(id: space.id, force: true)
                switch error {
                case .cancelled:
                    return .failure(.cancelled)
                case .tooLarge:
                    return .failure(.tooLarge)
                case .insufficientDisk:
                    return .failure(.insufficientDisk)
                case .notBound, .spaceFull, .unreadable, .saveFailed:
                    return .failure(.saveFailed)
                }
            case .success:
                // A short copy (staging changed under the
                // commit) is a failed import, not a smaller
                // entry. Staging is kept for retry.
                _ = await deleteSpaceImpl(id: space.id, force: true)
                return .failure(.saveFailed)
            }
        }
        // Deleted after the last file landed but before the
        // manifest persist: persisting would recreate the
        // directory and report success for a deleted space.
        // `persistImportedEntries` re-validates before and
        // after the queued write and rolls the batch back.
        if !imported.isEmpty {
            guard await persistImportedEntries(
                imported, spaceID: space.id
            ) else {
                _ = await deleteSpaceImpl(id: space.id, force: true)
                return .failure(
                    Task.isCancelled ? .cancelled : .saveFailed
                )
            }
        } else if Task.isCancelled {
            _ = await deleteSpaceImpl(id: space.id, force: true)
            return .failure(.cancelled)
        }
        guard self.space(id: space.id) != nil,
              (entriesBySpace[space.id]?.count ?? -1)
                == pending.files.count else {
            _ = await deleteSpaceImpl(id: space.id, force: true)
            return .failure(
                Task.isCancelled ? .cancelled : .saveFailed
            )
        }
        // Bound accounts deleted during the (possibly long)
        // copy: roll back instead of committing a space
        // locked to dead accounts.
        let liveAtEnd = liveAccountIDs()
        guard boundAccounts.allSatisfy({
            liveAtEnd.contains($0.id)
        }) else {
            _ = await deleteSpaceImpl(id: space.id, force: true)
            return .failure(.saveFailed)
        }
        // Only a verified commit discards the staging files.
        pending.discardStaging()
        return .success(space)
    }

    // MARK: Helpers

    /// Archive path for one entry inside a feed/export bundle.
    /// Display names are not unique in a space (renames and imports
    /// from older archives can collide, including by case alone), so
    /// collisions get a ` (n)` suffix instead of sharing one path —
    /// a shared path would let one entry's bytes silently stand in
    /// for another's on unzip/import.
    private nonisolated static func uniqueZipPath(
        fileName: String,
        usedNames: inout Set<String>
    ) -> String {
        let clean = sanitizedFileName(fileName)
        var candidate = clean
        var index = 2
        // Duplicate key matches the reader's: case-folded and
        // canonically composed, so two names differing only
        // by normalization cannot produce an archive our own
        // importer rejects as duplicate paths.
        func key(_ name: String) -> String {
            name.lowercased().precomposedStringWithCanonicalMapping
        }
        while usedNames.contains(key(candidate)) {
            let ext = (clean as NSString).pathExtension
            let stem = (clean as NSString).deletingPathExtension
            candidate = ext.isEmpty
                ? "\(stem) (\(index))"
                : "\(stem) (\(index)).\(ext)"
            index += 1
        }
        usedNames.insert(key(candidate))
        return "files/\(candidate)"
    }

    /// Strips path separators and control characters so a display name
    /// can never traverse out of its directory.
    nonisolated static func sanitizedFileName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:"))
            .joined(separator: "_")
        name = name.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map { Character($0) }
            .reduce(into: "") { $0.append($1) }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        // Trailing dots/spaces are folded by some filesystems
        // and rejected by our own ZIP reader: an export named
        // "report. " must still re-import.
        while name.hasSuffix(".") || name.hasSuffix(" ") {
            name.removeLast()
        }
        if name.isEmpty { name = "file" }
        // Cap by UTF-8 bytes, not characters: a 120-character
        // CJK/emoji name is up to 480 bytes, over the ZIP
        // reader's 255-byte component limit, so our own
        // export could not re-import.
        if name.utf8.count > 200 {
            let ext = (name as NSString).pathExtension
            var stem = (name as NSString).deletingPathExtension
            let extBytes = ext.isEmpty ? 0 : ext.utf8.count + 1
            while stem.utf8.count > 200 - extBytes, !stem.isEmpty {
                stem.removeLast()
            }
            if stem.isEmpty { stem = "file" }
            name = ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        return name
    }

    private func uniqueDisplayName(
        _ name: String,
        in spaceID: UUID,
        excluding excludedID: UUID? = nil
    ) -> String {
        let existing = Set(
            (entriesBySpace[spaceID] ?? [])
                .filter { $0.id != excludedID }
                .map { $0.fileName.lowercased() }
        )
        guard existing.contains(name.lowercased()) else { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for index in 2...999 {
            let candidate = ext.isEmpty
                ? "\(stem) (\(index))"
                : "\(stem) (\(index)).\(ext)"
            if !existing.contains(candidate.lowercased()) {
                return candidate
            }
        }
        return "\(stem)-\(UUID().uuidString.prefix(6))" + (ext.isEmpty ? "" : ".\(ext)")
    }

    nonisolated static func mimeType(forFileName name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if let type = UTType(filenameExtension: ext),
           let mime = type.preferredMIMEType {
            return mime
        }
        switch ext {
        case "md": return "text/markdown"
        case "json": return "application/json"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    private nonisolated static func textSummary(fileURL: URL, kind: SharedFileKind) -> String {
        guard kind == .text,
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return ""
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096),
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(160))
    }

    private nonisolated static func fileNameTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

// MARK: - Background persist writer

fileprivate struct SharedSpaceIndexFile: Codable, Sendable {
    var version: Int
    var enabled: Bool
    var spaces: [SharedSpace]
}

fileprivate struct SharedSpaceManifestFile: Codable, Sendable {
    var version: Int
    var spaceID: UUID
    var entries: [SharedFileEntry]
}

fileprivate enum SharedSpacePersistPayload: Sendable {
    case index(SharedSpaceIndexFile)
    case manifest(SharedSpaceManifestFile)

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Compact: pretty-printing only inflates the
        // serialize/fsync/re-parse cycle. Parsers read either
        // form.
        encoder.outputFormatting = [.sortedKeys]
        switch self {
        case .index(let value):
            return try? encoder.encode(value)
        case .manifest(let value):
            return try? encoder.encode(value)
        }
    }

    /// Whether `data` is a strictly valid current file of
    /// this payload's type: right format version, right space
    /// (manifests), within caps, no duplicate ids/names, and
    /// every entry individually valid -- the same bar `load()`
    /// applies. Mere decodability is not enough: a manifest
    /// from a newer version, for another space, or with
    /// entries `load()` would filter out (the degraded case)
    /// used to count as "valid" here and was rotated over
    /// `.bak`, destroying the only good backup. Anything
    /// failing this bar is archived aside as corrupt and
    /// `.bak` is preserved instead.
    func isValidCurrentFile(_ data: Data) -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        switch self {
        case .index:
            guard let index = try? decoder.decode(
                SharedSpaceIndexFile.self, from: data
            ), index.version == 1,
               index.spaces.count <= SharedSpaceStore.maxSpaces,
               Set(index.spaces.map(\.id)).count
                == index.spaces.count else {
                return false
            }
            return index.spaces.allSatisfy { space in
                !space.name.isEmpty && space.name.count <= 32
                    && Set(space.boundAccounts.map(\.id)).count
                        == space.boundAccounts.count
            }
        case .manifest(let expected):
            guard let manifest = try? decoder.decode(
                SharedSpaceManifestFile.self, from: data
            ), manifest.version == 1,
               manifest.spaceID == expected.spaceID,
               manifest.entries.count
                <= SharedSpaceStore.maxEntriesPerSpace else {
                return false
            }
            var seenIDs: Set<UUID> = []
            var seenStored: Set<String> = []
            return manifest.entries.allSatisfy { entry in
                entry.size >= 0
                    && entry.size <= SharedSpaceStore.maxFileSize
                    && !entry.fileName.isEmpty
                    && entry.fileName.count <= 255
                    && entry.storedFileName
                        == (entry.storedFileName as NSString)
                            .lastPathComponent
                    && !entry.storedFileName.contains("/")
                    && !entry.storedFileName.contains("\\")
                    && entry.summary.count <= 500
                    && entry.mimeType.count <= 128
                    && (entry.sourceAccountName?.count ?? 0) <= 64
                    && seenIDs.insert(entry.id).inserted
                    && seenStored.insert(
                        entry.storedFileName.lowercased()
                    ).inserted
            }
        }
    }
}

/// Serial background writer for the index and manifests:
/// encodes the snapshot, validates and rotates the previous
/// committed file into `.bak`, fsyncs and renames, all off the
/// main actor. Jobs run strictly FIFO in submission order with
/// no coalescing, so checked callers can rely on an earlier
/// manifest write landing before a later index write (space
/// creation/deletion ordering).
private final class SharedSpacePersistWriter: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "muselauncher.sharedspace-persist",
        qos: .userInitiated
    )
    /// Queue-confined rotation state: last bytes committed per
    /// file (keyed by size+mtime) and bytes last rotated into
    /// each `.bak`.
    private var committedCache: [URL: (size: Int, modified: Date, identity: String?, data: Data)] = [:]
    /// Bytes last rotated into each `.bak`, with the backup
    /// file's stat at that moment so a later skip can prove
    /// the backup on disk is still that exact file.
    private var lastBackup: [URL: (data: Data, size: Int, modified: Date, identity: String?)] = [:]

    func submit(
        payload: SharedSpacePersistPayload,
        to url: URL,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        queue.async {
            completion(self.write(payload, to: url))
        }
    }

    /// Drops cached rotation state for a deleted space's
    /// manifest, in queue order after any of its queued writes.
    func forget(_ url: URL) {
        queue.async {
            self.committedCache.removeValue(forKey: url)
            self.lastBackup.removeValue(forKey: url)
        }
    }

    private func write(
        _ payload: SharedSpacePersistPayload,
        to url: URL
    ) -> Bool {
        guard let data = payload.encoded() else { return false }
        // Write dedupe: identical bytes already committed (stat
        // proves the disk file is still that write) skip the
        // .bak rotation and both fsyncs.
        if let stat = Self.stat(of: url),
           let cached = committedCache[url],
           cached.size == stat.size, cached.modified == stat.modified,
           cached.identity == stat.identity, stat.identity != nil,
           cached.data == data {
            return true
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // Directory entries for a just-created containing
            // directory must be durable too, not only the file
            // entry atomicWrite syncs after its rename.
            try Self.syncDirectoryThrowing(
                url.deletingLastPathComponent()
            )
            try Self.syncDirectoryThrowing(
                url.deletingLastPathComponent()
                    .deletingLastPathComponent()
            )
            Self.pruneStaleTempFiles(for: url)
            if fm.fileExists(atPath: url.path) {
                // The bytes currently committed at `url`, when
                // they still decode: the stat-verified cache, or
                // a bounded read-back validated by decoding.
                let committed: Data?
                if let stat = Self.stat(of: url),
                   let cached = committedCache[url],
                   cached.size == stat.size,
                   cached.modified == stat.modified,
                   cached.identity == stat.identity,
                   stat.identity != nil {
                    committed = cached.data
                } else if let onDisk = Self.readBounded(url),
                          payload.isValidCurrentFile(onDisk) {
                    committed = onDisk
                } else {
                    committed = nil
                }
                if let committed {
                    // Skip re-writing a .bak only when it is
                    // proven to still hold exactly these bytes:
                    // recorded stat (size+mtime+identity) still
                    // matches, or a bounded read-back compares
                    // equal. Existence alone used to suffice, so
                    // an externally truncated/replaced .bak was
                    // trusted and the main write then destroyed
                    // the last good copy.
                    let backupURL = url.appendingPathExtension("bak")
                    let backupAlreadyGood: Bool
                    if let recorded = lastBackup[url],
                       recorded.data == committed,
                       let stat = Self.stat(of: backupURL),
                       stat.size == recorded.size,
                       stat.modified == recorded.modified,
                       stat.identity == recorded.identity,
                       stat.identity != nil {
                        backupAlreadyGood = true
                    } else if lastBackup[url] == nil,
                              Self.readBounded(backupURL) == committed {
                        backupAlreadyGood = true
                    } else {
                        backupAlreadyGood = false
                    }
                    if !backupAlreadyGood {
                        // Independent copy, never a hard link:
                        // a linked `.bak` shares the main file's
                        // inode, so any in-place damage to main
                        // (truncation, partial overwrite) would
                        // corrupt the backup in the same instant
                        // and leave nothing to fall back to.
                        // `atomicWrite` writes the committed
                        // bytes to a fresh temp inode, fsyncs
                        // the data, renames it over `.bak` and
                        // fsyncs the directory -- and all of
                        // that lands before the main write
                        // below, so a crash at any point leaves
                        // either the old main or a durable,
                        // independent backup of it.
                        try Self.atomicWrite(
                            committed,
                            to: backupURL
                        )
                        // Record only after the backup write
                        // (including its directory fsync) has
                        // fully landed. A partial rotation
                        // failure throws before the main write,
                        // leaves main untouched, and the next
                        // write re-rotates instead of trusting
                        // a half-landed backup.
                        if let stat = Self.stat(of: backupURL) {
                            lastBackup[url] = (
                                data: committed,
                                size: stat.size,
                                modified: stat.modified,
                                identity: stat.identity
                            )
                        } else {
                            lastBackup.removeValue(forKey: url)
                        }
                    }
                } else {
                    // Damaged main: archive it aside untouched
                    // and preserve `.bak`, instead of rotating
                    // the damage over the last good backup. If
                    // the archive copy fails, the write is
                    // refused rather than destroying the only
                    // copy.
                    let stamp = Int(Date().timeIntervalSince1970)
                    let archive = url.appendingPathExtension(
                        "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
                    )
                    try Self.archiveCorruptCopy(
                        from: url, to: archive
                    )
                    // Cap corrupt archives per file (newest 5):
                    // every write against a damaged main added
                    // another copy forever.
                    let directory = url.deletingLastPathComponent()
                    let prefix = url.lastPathComponent + ".corrupt-"
                    if let names = try? fm.contentsOfDirectory(
                        atPath: directory.path
                    ) {
                        let archives = names
                            .filter { $0.hasPrefix(prefix) }
                            .sorted {
                                let a = (try? fm.attributesOfItem(
                                    atPath: directory
                                        .appendingPathComponent($0).path
                                ))?[.modificationDate] as? Date
                                    ?? .distantPast
                                let b = (try? fm.attributesOfItem(
                                    atPath: directory
                                        .appendingPathComponent($1).path
                                ))?[.modificationDate] as? Date
                                    ?? .distantPast
                                return a > b
                            }
                        for name in archives.dropFirst(5) {
                            try? fm.removeItem(
                                at: directory.appendingPathComponent(name)
                            )
                        }
                    }
                }
            }
            try Self.atomicWrite(data, to: url)
            if let stat = Self.stat(of: url), stat.size == data.count {
                committedCache[url] = (
                    size: stat.size,
                    modified: stat.modified,
                    identity: stat.identity,
                    data: data
                )
            } else {
                committedCache.removeValue(forKey: url)
            }
            // Aged corrupt archives clear eventually (newest
            // one kept): they used to accumulate forever once
            // the cap-5 rotation stopped adding new ones.
            Self.pruneAgedCorruptArchives(for: url)
            return true
        } catch {
            // Unknown on-disk state (e.g. rename landed but the
            // directory fsync failed): drop cached rotation
            // state so the next write re-reads and re-validates
            // from disk instead of trusting stale cache.
            committedCache.removeValue(forKey: url)
            lastBackup.removeValue(forKey: url)
            return false
        }
    }

    private static func stat(
        of url: URL
    ) -> (size: Int, modified: Date, identity: String?)? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue,
              let modified = attributes?[.modificationDate] as? Date else {
            return nil
        }
        var identity: String?
        if let device = (attributes?[.systemNumber] as? NSNumber)?
                .uint64Value,
           let inode = (attributes?[.systemFileNumber] as? NSNumber)?
                .uint64Value {
            identity = "\(device):\(inode)"
        }
        return (size: size, modified: modified, identity: identity)
    }

    /// Streams a damaged main file aside (temp + fsync +
    /// rename + directory fsync), so a crash mid-archive
    /// cannot leave a partial corrupt copy as the only record
    /// before the main write replaces the original. Throws on
    /// failure; the caller then refuses the write and `.bak`
    /// stays preserved.
    private static func archiveCorruptCopy(
        from source: URL, to archive: URL
    ) throws {
        let fm = FileManager.default
        let tmp = archive.appendingPathExtension(
            "tmp-\(UUID().uuidString.prefix(8))"
        )
        do {
            guard fm.createFile(atPath: tmp.path, contents: nil),
                  let reader = try? FileHandle(forReadingFrom: source),
                  let writer = try? FileHandle(forWritingTo: tmp)
            else {
                throw CocoaError(.fileWriteUnknown)
            }
            do {
                while true {
                    let chunk = try reader.read(upToCount: 1 << 20)
                        ?? Data()
                    if chunk.isEmpty { break }
                    try writer.write(contentsOf: chunk)
                }
                try writer.synchronize()
                try writer.close()
                try reader.close()
            } catch {
                try? writer.close()
                try? reader.close()
                throw error
            }
            try fm.moveItem(at: tmp, to: archive)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        try syncDirectoryThrowing(archive.deletingLastPathComponent())
    }

    /// Deletes `*.tmp-*` debris for this file older than a
    /// minute. The writer is serial, so a temp that old
    /// cannot belong to an in-flight write of this file.
    private static func pruneStaleTempFiles(for url: URL) {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".tmp-"
        let cutoff = Date().addingTimeInterval(-60)
        guard let names = try? fm.contentsOfDirectory(
            atPath: directory.path
        ) else { return }
        for name in names where name.hasPrefix(prefix) {
            let candidate = directory.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(
                atPath: candidate.path
            ))?[.modificationDate] as? Date
            if let modified, modified < cutoff {
                try? fm.removeItem(at: candidate)
            }
        }
    }

    /// Deletes corrupt archives for this file older than
    /// 30 days, keeping the newest one for manual recovery.
    private static func pruneAgedCorruptArchives(for url: URL) {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        let cutoff = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        guard let names = try? fm.contentsOfDirectory(
            atPath: directory.path
        ) else { return }
        var archives: [(url: URL, modified: Date)] = []
        for name in names where name.hasPrefix(prefix) {
            let candidate = directory.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(
                atPath: candidate.path
            ))?[.modificationDate] as? Date ?? .distantPast
            archives.append((candidate, modified))
        }
        archives.sort { $0.modified > $1.modified }
        for archive in archives.dropFirst()
        where archive.modified < cutoff {
            try? fm.removeItem(at: archive.url)
        }
    }

    /// Bounded read of the current file for rotation
    /// validation: oversized files are rejected by stat
    /// without being loaded whole.
    private static func readBounded(_ url: URL) -> Data? {
        let limit = 16 * 1024 * 1024
        guard let stat = stat(of: url), stat.size <= limit,
              let data = try? Data(contentsOf: url),
              data.count <= limit else {
            return nil
        }
        return data
    }

    /// Write-temp-fsync-rename, then fsync the containing
    /// directory so the new directory entry itself survives a
    /// crash. Directory fsync failure is thrown, not
    /// swallowed: durability is exactly what this write
    /// promises its caller. The temp entry is also synced
    /// before the rename. Callers treat a throw as a failed
    /// persist and roll back; the writer drops its cached
    /// rotation state so the next write re-validates from
    /// disk (the rename may already have landed).
    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let tmp = url.appendingPathExtension(
            "tmp-\(UUID().uuidString.prefix(8))"
        )
        do {
            guard fm.createFile(atPath: tmp.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: tmp)
            do {
                if !data.isEmpty {
                    try handle.write(contentsOf: data)
                }
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            try syncDirectoryThrowing(url.deletingLastPathComponent())
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        try syncDirectoryThrowing(url.deletingLastPathComponent())
    }

    /// Directory fsync with a couple of immediate retries for
    /// transient errors; the final failure propagates.
    private static func syncDirectoryThrowing(
        _ directory: URL
    ) throws {
        var lastError: Error = CocoaError(.fileWriteUnknown)
        for _ in 0..<3 {
            do {
                try SharedSpaceStore.syncDirectoryThrowing(directory)
                return
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}
