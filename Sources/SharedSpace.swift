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
/// Import progress, isolated from SharedSpaceStore (66):
/// progress ticks used to publish on the store itself, so
/// every tick re-rendered the whole space detail page
/// (entry list included). Only the progress overlay
/// observes this object now.
@MainActor
final class SharedSpaceImportProgress: ObservableObject {
    @Published private(set) var progress: Double?
    @Published private(set) var importingName: String?

    func begin(name: String) {
        importingName = name
        progress = 0
    }

    func update(_ fraction: Double) {
        progress = fraction
    }

    func finish() {
        progress = nil
        importingName = nil
    }
}

@MainActor
final class SharedSpaceStore: ObservableObject {
    @Published private(set) var spaces: [SharedSpace] = []
    @Published private(set) var entriesBySpace: [UUID: [SharedFileEntry]] = [:]
    /// Spaces whose manifest could not be read (files kept on disk).
    @Published private(set) var degradedSpaceIDs: Set<UUID> = []
    @Published private(set) var isEnabled: Bool = true
    @Published var saveError: String?
    /// Import progress 0...1 while copying, nil when idle.
    /// Isolated reporter (66): see SharedSpaceImportProgress.
    let importProgressReporter = SharedSpaceImportProgress()
    /// Ownership token for the progress fields above: each
    /// import claims a new generation, and only the current
    /// generation may publish progress or clear it, so a
    /// late callback (or completion) from a superseded
    /// concurrent import cannot overwrite/clear a newer
    /// import's progress.
    private var importProgressGeneration = 0
    /// Spaces deleted this launch. An import that was
    /// copying bytes while its space was deleted must not
    /// recreate the directory/manifest afterwards; UUIDs
    /// are never reused, so the tombstone is permanent
    /// for the process.
    private var deletedSpaceIDs: Set<UUID> = []

    /// Reference-design cap for a single stored file.
    nonisolated static let maxFileSize: Int64 = 256 * 1024 * 1024
    /// In-page JS feed cap (base64 through evaluateJavaScript).
    nonisolated static let maxFeedSize: Int64 = 10 * 1024 * 1024
    nonisolated static let maxSpaces = 100
    /// Entry-metadata file inside each space directory and
    /// at the root of every .musespace.zip bundle.
    nonisolated static let manifestFileName = "manifest.json"
    nonisolated static let maxEntriesPerSpace = 500
    /// Mobile archive cap: total file bytes in one space
    /// export/import bundle (manifest counted separately).
    /// Lowered from 512MB: staging + commit copies multiply
    /// disk use, and extraction is now streamed per entry.
    nonisolated static let maxArchiveFileTotal: Int64 =
        256 * 1024 * 1024

    /// Shared by the feed-bundle and space-export manifests
    /// (the export loop formatted one date per entry, each
    /// allocating a fresh formatter). Default options, never
    /// mutated after creation; ISO8601DateFormatter string
    /// conversion is thread-safe, and both callers run in
    /// detached tasks.
    private nonisolated static let exportISO8601Formatter =
        ISO8601DateFormatter()

    private let fileManager = FileManager.default

    /// Resolved once; was computed, so every fileURL/manifest
    /// lookup paid a search-path query. Pure path computation:
    /// no createDirectory syscall here (it ran in init via
    /// loadAsync) -- writeJSON creates the parent directory
    /// before writing, and load tolerates a missing directory.
    private static var cachedRootDirectory: URL?
    private var rootDirectory: URL {
        if let cached = Self.cachedRootDirectory { return cached }
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("SharedSpace", isDirectory: true)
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
        spaceDirectory(spaceID).appendingPathComponent(Self.manifestFileName)
    }

    func fileURL(spaceID: UUID, entry: SharedFileEntry) -> URL {
        filesDirectory(spaceID)
            .appendingPathComponent((entry.storedFileName as NSString).lastPathComponent)
    }

    /// Serial queue for index/manifest IO: load reads (index
    /// + up to 100 manifests) and writeJSON encode/verify/
    /// rotation/fsync run here, never on the main actor.
    private static let ioQueue = DispatchQueue(
        label: "muselauncher.sharedspace.io", qos: .userInitiated
    )
    /// False until the async load publishes. Persists are
    /// refused before then (callers roll back), so a mutation
    /// in the load window can never overwrite the on-disk
    /// index/manifests with the empty initial state.
    private var isLoaded = false
    /// Index file existed but neither it nor .bak decoded: the
    /// empty in-memory library is NOT truth. Blocked: every
    /// persist/import refuses, so corrupt bytes are never
    /// overwritten by an empty index (56 audit P1-1).
    @Published private(set) var isIndexBlocked = false

    init() {
        loadAsync()
        // Staged feed/export copies live in Documents (visible in
        // Files) for manual picking; they are not an archive.
        // Prune stale ones at launch so sensitive file copies do
        // not accumulate indefinitely. Both prunes are directory
        // scans + deletes and only ever remove stale (>24h /
        // beyond the newest 20) items, so they run detached
        // instead of blocking first frame; a copy staged in the
        // meantime is newest and kept, and import staging only
        // loses >24h-old directories.
        let pickDirectory = manualPickDirectory
        Task.detached(priority: .utility) {
            Self.pruneStagedCopies(in: pickDirectory)
            // Import staging left by a killed/crashed session.
            Self.pruneImportStaging()
        }
    }

    // MARK: Loading

    private struct IndexFile: Codable, Sendable {
        var version: Int
        var enabled: Bool
        var spaces: [SharedSpace]
    }

    private struct ManifestFile: Codable, Sendable {
        var version: Int
        var spaceID: UUID
        var entries: [SharedFileEntry]
    }

    private nonisolated static func jsonEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Compact: manifests are rewritten on the main actor per
        // entry mutation; pretty-printing only inflates the
        // serialize/fsync/re-parse cycle. Parsers read either form.
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private nonisolated static func jsonDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Load on the serial IO queue, publish on the main
    /// actor: index + up to 100 manifest reads/decodes used
    /// to block first frame in init. Spaces appear a beat
    /// after launch; persists are refused until published
    /// (isLoaded), so nothing can overwrite disk state from
    /// the empty initial memory.
    private func loadAsync() {
        let root = rootDirectory
        // Utility QoS for the load only: it must not compete
        // with first frame / first page load. Writes on the
        // same serial queue keep userInitiated, and ordering
        // (load enqueued first) is unchanged.
        Self.ioQueue.async(qos: .utility) { [weak self] in
            let indexURL = root.appendingPathComponent(
                "workspaces.json"
            )
            let index = Self.readJSON(
                IndexFile.self, from: indexURL
            ) ?? Self.readJSON(
                IndexFile.self,
                from: indexURL.appendingPathExtension("bak")
            )
            var loadedSpaces: [SharedSpace] = []
            var loadedEntries: [UUID: [SharedFileEntry]] = [:]
            var loadedDegraded: Set<UUID> = []
            var loadedEnabled = true
            // var, not let (P2-14): a load that TRUNCATES
            // (over-cap spaces, duplicate ids, deduped
            // bound accounts) must also block index
            // persist -- otherwise the next index write
            // permanently drops what truncation hid.
            var indexBlocked = index == nil && (FileManager.default.fileExists(atPath: indexURL.path) || FileManager.default.fileExists(atPath: indexURL.appendingPathExtension("bak").path))
            if let index {
                loadedEnabled = index.enabled
                // Duplicate space IDs (corrupt/tampered index)
                // would share one directory/manifest and
                // overwrite each other's entries: keep the
                // first, drop later duplicates. Bound
                // accounts dedupe the same way.
                var seenSpaceIDs: Set<UUID> = []
                let dedupedSpaces = index.spaces.filter {
                    seenSpaceIDs.insert($0.id).inserted
                }
                if dedupedSpaces.count != index.spaces.count
                    || dedupedSpaces.count > Self.maxSpaces {
                    indexBlocked = true
                }
                loadedSpaces = Array(
                    dedupedSpaces.prefix(Self.maxSpaces)
                ).map { space in
                    var space = space
                    var seenBound: Set<UUID> = []
                    let boundBefore = space.boundAccounts.count
                    space.boundAccounts = space.boundAccounts
                        .filter { seenBound.insert($0.id).inserted }
                    if space.boundAccounts.count != boundBefore {
                        indexBlocked = true
                    }
                    return space
                }
                for space in loadedSpaces {
                    let manifestURL = root
                        .appendingPathComponent(
                            space.id.uuidString,
                            isDirectory: true
                        )
                        .appendingPathComponent(Self.manifestFileName)
                    if let manifest = Self.readJSON(
                           ManifestFile.self, from: manifestURL
                       ) ?? Self.readJSON(
                           ManifestFile.self,
                           from: manifestURL
                               .appendingPathExtension("bak")
                       ), manifest.spaceID == space.id {
                        // Duplicate entry IDs / stored names
                        // (corrupt/tampered manifest) would
                        // alias two entries to one file and
                        // break delete/rename identity: keep
                        // the first of each.
                        var seenEntryIDs: Set<UUID> = []
                        var seenStoredNames: Set<String> = []
                        let filteredEntries = manifest.entries
                                .filter {
                                    // storedFileName is a bare
                                    // file name (57 P2): a
                                    // corrupt/tampered manifest
                                    // carrying "../" or a path
                                    // must not alias files
                                    // outside files/ on
                                    // delete/rename/share.
                                    !$0.storedFileName.isEmpty
                                        && !$0.storedFileName
                                            .contains("/")
                                        && !$0.storedFileName
                                            .contains("\\")
                                        && $0.storedFileName != ".."
                                        && $0.storedFileName != "."
                                        && seenEntryIDs.insert($0.id)
                                            .inserted
                                        && seenStoredNames.insert(
                                            $0.storedFileName
                                                .lowercased()
                                        ).inserted
                                }
                        // Truncation/dedupe on load marks the
                        // space degraded (P2-14): manifest
                        // persist is refused for degraded
                        // spaces, so the hidden entries are
                        // not permanently dropped by the
                        // next write; the original manifest
                        // stays on disk untouched.
                        if filteredEntries.count
                            != manifest.entries.count
                            || filteredEntries.count
                                > Self.maxEntriesPerSpace {
                            loadedDegraded.insert(space.id)
                        }
                        loadedEntries[space.id] = Array(
                            filteredEntries
                                .prefix(Self.maxEntriesPerSpace)
                        ).map { entry in
                            var entry = entry
                            entry.size = min(
                                max(entry.size, 0),
                                Self.maxFileSize
                            )
                            return entry
                        }
                    } else if FileManager.default.fileExists(
                        atPath: manifestURL.path
                    ) || FileManager.default.fileExists(
                        atPath: manifestURL
                            .appendingPathExtension("bak").path
                    ) {
                        // Manifest present but unreadable: keep
                        // the space and its files, flag it,
                        // never wipe anything at launch.
                        loadedEntries[space.id] = []
                        loadedDegraded.insert(space.id)
                    } else {
                        loadedEntries[space.id] = []
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.isEnabled = loadedEnabled
                    self.spaces = loadedSpaces
                    self.entriesBySpace = loadedEntries
                    self.degradedSpaceIDs = loadedDegraded
                    self.isIndexBlocked = indexBlocked
                    if indexBlocked { self.saveError = "save_failed" }
                    self.isLoaded = true
                }
            }
        }
    }

    private nonisolated static func readJSON<T: Decodable>(
        _ type: T.Type, from url: URL
    ) -> T? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        if let size = attributes?[.size] as? NSNumber,
           // int64Value: intValue truncates past 2GB and could
           // wrap a huge file under this cap, reading it whole.
           size.int64Value > 16 * 1024 * 1024 {
            return nil
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= 16 * 1024 * 1024 else {
            return nil
        }
        return try? Self.jsonDecoder().decode(type, from: data)
    }

    /// Atomic write with .bak rotation: the previously committed
    /// file becomes the backup before the new one lands -- but only
    /// when that file still decodes. Rotating a damaged/degraded
    /// main (corrupt manifest, truncated index) into .bak would
    /// destroy the last good backup in the very act of recovering;
    /// instead the damaged file is archived aside untouched, .bak
    /// is preserved, and the new file lands. If the damaged file
    /// cannot be archived, the write is refused rather than
    /// destroying the only copy.
    /// Last bytes this store committed per file, keyed by
    /// size+mtime. writeJSON used to re-read and fully decode the
    /// current file (twice) on the main actor just to decide the
    /// .bak rotation; a stat match proves the disk file is still
    /// the valid one we wrote. Any mismatch falls back to the
    /// read+decode check below.
    private var committedCache: [URL: (size: Int64, modified: Date, data: Data)] = [:]
    /// Bytes last rotated into each file's `.bak` this launch.
    private var lastBackupData: [URL: Data] = [:]

    private nonisolated static func stat(
        of url: URL
    ) -> (size: Int64, modified: Date)? {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value,
              let modified = attributes?[.modificationDate] as? Date else {
            return nil
        }
        return (size: size, modified: modified)
    }

    /// Synchronous Bool contract preserved (callers roll
    /// back on false), but encode + verify-read + rotation +
    /// fsync run on the serial IO queue; the main actor only
    /// waits and applies the returned cache updates.
    private func writeJSON<T: Codable & Sendable>(
        _ value: T, to url: URL
    ) -> Bool {
        let cachedBefore = committedCache[url]
        let backupBefore = lastBackupData[url]
        let outcome: WriteOutcome = Self.ioQueue.sync {
            Self.performWriteJSON(
                value, to: url,
                cachedBefore: cachedBefore,
                backupBefore: backupBefore
            )
        }
        if outcome.success {
            committedCache[url] = outcome.cache
            if let lastBackup = outcome.lastBackup {
                lastBackupData[url] = lastBackup
            }
        }
        return outcome.success
    }

    private struct WriteOutcome {
        var success: Bool
        var cache: (size: Int64, modified: Date, data: Data)?
        var lastBackup: Data?
    }

    private nonisolated static func performWriteJSON<
        T: Codable & Sendable
    >(
        _ value: T, to url: URL,
        cachedBefore: (size: Int64, modified: Date, data: Data)?,
        backupBefore: Data?
    ) -> WriteOutcome {
        guard let data = try? Self.jsonEncoder().encode(value) else {
            return WriteOutcome(
                success: false, cache: cachedBefore,
                lastBackup: backupBefore
            )
        }
        // Write dedupe: identical bytes already committed (stat
        // proves the disk file is still that write) skip the
        // .bak rotation and both fsyncs. Rename-to-same-name and
        // other no-op mutations used to pay full price.
        if let stat = Self.stat(of: url),
           let cached = cachedBefore,
           cached.size == stat.size, cached.modified == stat.modified,
           cached.data == data {
            return WriteOutcome(
                success: true, cache: cachedBefore,
                lastBackup: backupBefore
            )
        }
        var lastBackup = backupBefore
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: url.path) {
                let cachedCommitted: Data? = {
                    guard let stat = Self.stat(of: url),
                          let cached = cachedBefore,
                          cached.size == stat.size,
                          cached.modified == stat.modified else {
                        return nil
                    }
                    return cached.data
                }()
                if let committed = cachedCommitted
                    ?? (readJSON(T.self, from: url) != nil
                        ? try? Data(contentsOf: url) : nil) {
                    // Skip re-writing a .bak that already holds
                    // exactly these bytes.
                    if backupBefore != committed
                        || !FileManager.default.fileExists(
                            atPath: url.appendingPathExtension("bak").path
                        ) {
                        // `committed` is exactly the bytes currently
                        // at `url` (stat-verified cache hit, or just
                        // read back from disk), and that file was
                        // fsynced when it landed. Hard-linking it
                        // into `.bak` therefore preserves the same
                        // durable inode with no byte copy and no
                        // second data fsync; the main write below
                        // replaces `url` with a fresh inode, leaving
                        // `.bak` on the old one. Nothing ever edits
                        // these files in place, so the shared inode
                        // cannot change under the backup. Fall back
                        // to a full atomic copy if linking fails.
                        do {
                            try atomicLinkBackup(
                                from: url,
                                to: url.appendingPathExtension("bak")
                            )
                        } catch {
                            try atomicWrite(
                                committed,
                                to: url.appendingPathExtension("bak")
                            )
                        }
                        lastBackup = committed
                    }
                } else {
                    let stamp = Int(Date().timeIntervalSince1970)
                    let archive = url.appendingPathExtension(
                        "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
                    )
                    try FileManager.default.copyItem(at: url, to: archive)
                    CorruptArchives.prune(for: url, keeping: 3)
                }
            }
            try atomicWrite(data, to: url)
            var cache: (size: Int64, modified: Date, data: Data)?
            if let stat = Self.stat(of: url),
               stat.size == Int64(data.count) {
                cache = (
                    size: stat.size, modified: stat.modified,
                    data: data
                )
            }
            return WriteOutcome(
                success: true, cache: cache, lastBackup: lastBackup
            )
        } catch {
            return WriteOutcome(
                success: false, cache: cachedBefore,
                lastBackup: lastBackup
            )
        }
    }

    /// Write-temp-fsync-rename, with the temp file written through
    /// a single handle (the old path wrote the bytes, reopened the
    /// file, then fsynced). The file data is fsynced before the
    /// rename lands, exactly as before; the containing directory
    /// is fsynced after the rename so the new directory entry
    /// itself is durable across a crash, which the old code did
    /// not guarantee. Directory fsync is best-effort: the rename
    /// has already landed, so failing the write here would report
    /// failure for a file that is in fact committed and desync
    /// callers' rollback logic from disk.
    private nonisolated static func atomicWrite(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            guard FileManager.default.createFile(atPath: tmp.path, contents: nil) else {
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
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        syncDirectory(url.deletingLastPathComponent())
    }

    /// Atomically points `url` at the same inode as `source` via a
    /// hard link staged under a temp name, then renames it over
    /// `url` and fsyncs the directory. The source bytes were
    /// fsynced when `source` itself landed, so no data copy or
    /// data fsync is needed for the backup to be durable.
    private nonisolated static func atomicLinkBackup(from source: URL, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            try FileManager.default.linkItem(at: source, to: tmp)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        syncDirectory(url.deletingLastPathComponent())
    }

    /// Best-effort fsync of a directory so a rename inside it
    /// survives a crash. See `atomicWrite` for why failures are
    /// not propagated.
    private nonisolated static func syncDirectory(_ directory: URL) {
        guard let handle = try? FileHandle(forReadingFrom: directory) else {
            return
        }
        try? handle.synchronize()
        try? handle.close()
    }

    @discardableResult
    private func persistIndex() -> Bool {
        guard isLoaded, !isIndexBlocked else { if isIndexBlocked { saveError = "save_failed" }; return false }
        let ok = writeJSON(
            IndexFile(version: 1, enabled: isEnabled, spaces: spaces),
            to: indexFileURL
        )
        if !ok { saveError = "save_failed" }
        return ok
    }

    /// Explicit degraded-space recovery (P2-5). The UI used
    /// to promise "adding a file rebuilds the manifest" while
    /// importEntry refused degraded spaces, leaving deletion
    /// (and total file loss) as the only exit. Recovery keeps
    /// the filtered in-memory entries when present; when the
    /// manifest was unreadable it rebuilds entries from the
    /// files actually on disk. writeJSON archives a corrupt
    /// main aside / rotates a decodable one into .bak, so the
    /// original manifest bytes are preserved either way. Any
    /// failure restores the degraded flag and in-memory list.
    @discardableResult
    func recoverDegradedSpace(spaceID: UUID) -> Bool {
        guard isLoaded, !isIndexBlocked,
              degradedSpaceIDs.contains(spaceID),
              space(id: spaceID) != nil,
              !deletedSpaceIDs.contains(spaceID) else {
            saveError = "save_failed"
            return false
        }
        let previous = entriesBySpace[spaceID] ?? []
        var recovered = previous
        if recovered.isEmpty {
            let directory = filesDirectory(spaceID)
            let names = (try? FileManager.default
                .contentsOfDirectory(atPath: directory.path)) ?? []
            var seen: Set<String> = []
            recovered = names.sorted().compactMap { name in
                guard !name.hasPrefix("."),
                      seen.insert(name.lowercased()).inserted
                else { return nil }
                let url = directory.appendingPathComponent(name)
                let attributes = try? FileManager.default
                    .attributesOfItem(atPath: url.path)
                guard (attributes?[.type] as? FileAttributeType)
                        == .typeRegular else { return nil }
                let size = min(
                    max(
                        (attributes?[.size] as? NSNumber)?
                            .int64Value ?? 0, 0
                    ),
                    Self.maxFileSize
                )
                let modified = attributes?[.modificationDate]
                    as? Date ?? Date()
                return SharedFileEntry(
                    id: UUID(),
                    fileName: name,
                    storedFileName: name,
                    size: size,
                    kind: SharedFileKind.detect(
                        fileName: name, mimeType: ""
                    ),
                    mimeType: "",
                    summary: "",
                    sourceAccountID: nil,
                    sourceAccountName: nil,
                    createdAt: modified
                )
            }
            recovered = Array(
                recovered.prefix(Self.maxEntriesPerSpace)
            )
        }
        entriesBySpace[spaceID] = recovered
        degradedSpaceIDs.remove(spaceID)
        guard persistManifest(spaceID: spaceID) else {
            entriesBySpace[spaceID] = previous
            degradedSpaceIDs.insert(spaceID)
            saveError = "save_failed"
            return false
        }
        saveError = nil
        return true
    }

    @discardableResult
    private func persistManifest(spaceID: UUID) -> Bool {
        // A deleted space's manifest must never be rewritten
        // (that recreates its directory after deletion).
        // Degraded (manifest unreadable) spaces are read-only:
        // persisting the empty in-memory entry list would erase
        // the on-disk manifest and orphan every real file.
        guard isLoaded, !isIndexBlocked,
              !degradedSpaceIDs.contains(spaceID),
              space(id: spaceID) != nil,
              !deletedSpaceIDs.contains(spaceID) else {
            if isIndexBlocked || degradedSpaceIDs.contains(spaceID) { saveError = "save_failed" }
            return false
        }
        let ok = writeJSON(
            ManifestFile(
                version: 1,
                spaceID: spaceID,
                entries: entriesBySpace[spaceID] ?? []
            ),
            to: manifestFileURL(spaceID)
        )
        if !ok { saveError = "save_failed" }
        return ok
    }

    func setEnabled(_ enabled: Bool) {
        guard isLoaded, isEnabled != enabled else { return }
        let old = isEnabled
        isEnabled = enabled
        if !persistIndex() {
            isEnabled = old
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

    /// Saturating size sum: manifest entry sizes are clamped
    /// on load, but no sum of them may ever overflow/trap.
    nonisolated static func saturatingTotal(
        _ sizes: [Int64]
    ) -> Int64 {
        var total: Int64 = 0
        for size in sizes {
            let clamped = min(max(size, 0), maxFileSize)
            let (sum, overflow) = total.addingReportingOverflow(
                clamped
            )
            if overflow { return Int64.max }
            total = sum
        }
        return total
    }

    func totalSize(for spaceID: UUID) -> Int64 {
        Self.saturatingTotal(
            (entriesBySpace[spaceID] ?? []).map(\.size)
        )
    }

    /// Creates a space with a locked binding. At least one bound
    /// account is required and the caller must have selected them
    /// explicitly (the UI preselects nobody).
    @discardableResult
    func createSpace(
        name: String,
        colorHex: String,
        boundAccounts: [SharedSpace.BoundAccount]
    ) -> SharedSpace? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLoaded, !isIndexBlocked, !trimmed.isEmpty, trimmed.count <= 32,
              !boundAccounts.isEmpty,
              spaces.count < Self.maxSpaces else {
            return nil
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
        do {
            try fileManager.createDirectory(
                at: filesDirectory(space.id),
                withIntermediateDirectories: true
            )
        } catch {
            saveError = "save_failed"
            return nil
        }
        spaces.append(space)
        entriesBySpace[space.id] = []
        // Manifest BEFORE index: if the index landed first and
        // the manifest then failed, rollback deleted the
        // directory but the on-disk index still listed the
        // space, resurrecting it (degraded) on next launch.
        // Manifest-first failure leaves only an unindexed
        // directory, which rollback removes and nothing reads.
        guard persistManifest(spaceID: space.id), persistIndex() else {
            spaces.removeAll { $0.id == space.id }
            entriesBySpace.removeValue(forKey: space.id)
            try? fileManager.removeItem(at: spaceDirectory(space.id))
            return nil
        }
        return space
    }

    /// Renames a space. The binding itself can never be edited.
    @discardableResult
    func renameSpace(id: UUID, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32,
              let index = spaces.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let old = spaces[index].name
        spaces[index].name = String(trimmed.prefix(32))
        if persistIndex() { return true }
        spaces[index].name = old
        return false
    }

    /// Deletes a space, its manifest and all of its files. This is the
    /// only way to dissolve a binding.
    func deleteSpace(id: UUID) {
        deletedSpaceIDs.insert(id)
        let removedSpaces = spaces
        let removedEntries = entriesBySpace[id]
        let wasDegraded = degradedSpaceIDs.contains(id)
        spaces.removeAll { $0.id == id }
        entriesBySpace.removeValue(forKey: id)
        degradedSpaceIDs.remove(id)
        // Drop every per-space cache: a stale sorted-entries
        // entry would retain the deleted file list, and stale
        // manifest write caches would keep its bytes (and
        // could false-hit if the path were ever recreated).
        // Persist the index BEFORE deleting any file: if the
        // persist fails, restore in-memory state and keep the
        // directory, instead of leaving an index that still
        // lists a space whose files are gone.
        guard persistIndex() else {
            deletedSpaceIDs.remove(id)
            spaces = removedSpaces
            entriesBySpace[id] = removedEntries
            if wasDegraded { degradedSpaceIDs.insert(id) }
            return
        }
        sortedEntriesCache.removeValue(forKey: id)
        let manifestURL = manifestFileURL(id)
        committedCache.removeValue(forKey: manifestURL)
        lastBackupData.removeValue(forKey: manifestURL)
        // Directory removal (potentially hundreds of MB of
        // files) off the main actor; the space is already
        // gone from the index and every cache above, so
        // nothing can observe or resurrect it meanwhile.
        let directory = spaceDirectory(id)
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: directory)
        }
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
        guard let space = self.space(id: spaceID) else { return .missing }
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
        guard let space = self.space(id: spaceID) else { return [] }
        return space.boundAccounts.compactMap { bound in
            accounts.first { $0.id == bound.id }
        }
    }

    // MARK: Importing files

    enum ImportError: Error, Equatable {
        case notBound
        case tooLarge
        case spaceFull
        case unreadable
        case saveFailed
    }

    /// Copies picked files into the space. `actingAccountID` is the
    /// account the user is operating as and must be bound. Copies run
    /// off the main actor with progress; security-scoped access is
    /// held for the whole copy and always released.
    ///
    /// The manifest is persisted once for the whole batch (after
    /// the last file, or after the last landed file on a partial
    /// failure), not once per file: every persist rewrites the
    /// manifest and its `.bak` with an fsync each on the main
    /// actor, so a large batch used to pay up to two main-thread
    /// fsyncs per file. Entries are appended in memory as they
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
        guard let actingAccount, canUse(spaceID: spaceID, accountID: actingAccount.id) else {
            return .failure(.notBound)
        }
        var importedEntries: [SharedFileEntry] = []
        importedEntries.reserveCapacity(urls.count)
        for url in urls {
            // Space deleted / binding lost mid-batch: stop
            // instead of copying more files into it.
            guard space(id: spaceID) != nil,
                  !deletedSpaceIDs.contains(spaceID),
                  canUse(
                      spaceID: spaceID,
                      accountID: actingAccount.id
                  ) else {
                if importedEntries.isEmpty {
                    return .failure(.notBound)
                }
                guard await persistImportedEntries(
                    importedEntries, spaceID: spaceID
                ) else {
                    return .failure(.saveFailed)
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
                if importedEntries.isEmpty { return .failure(error) }
                // Partial success: keep what landed, report the count.
                guard await persistImportedEntries(importedEntries, spaceID: spaceID) else {
                    return .failure(.saveFailed)
                }
                return .success(importedEntries.count)
            }
        }
        guard await persistImportedEntries(importedEntries, spaceID: spaceID) else {
            return .failure(.saveFailed)
        }
        return .success(importedEntries.count)
    }

    /// Persists the manifest once for a batch of entries that were
    /// appended with `persistManifestAfter: false`. On failure the
    /// batch is rolled back so in-memory entries and the on-disk
    /// manifest stay in agreement. Only a landed manifest rebuild
    /// clears the degraded flag; clearing it before the write
    /// would let a failed import present the space as healthy
    /// (and exportable as empty).
    private func persistImportedEntries(
        _ entries: [SharedFileEntry],
        spaceID: UUID
    ) async -> Bool {
        guard !entries.isEmpty else { return true }
        // Deleted while the batch copied: roll the files
        // back, never rewrite the manifest into a recreated
        // directory.
        guard space(id: spaceID) != nil,
              !deletedSpaceIDs.contains(spaceID) else {
            await rollbackImportedEntries(entries, spaceID: spaceID)
            return false
        }
        guard persistManifest(spaceID: spaceID) else {
            await rollbackImportedEntries(entries, spaceID: spaceID)
            return false
        }
        return true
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
        await Task.detached(priority: .userInitiated) {
            for url in urls {
                try? FileManager.default.removeItem(at: url)
            }
        }.value
    }

    func importOneFile(
        spaceID: UUID,
        sourceURL: URL,
        displayName: String,
        sourceAccount: Account?,
        sourceAccountNameOverride: String? = nil
    ) async -> Result<SharedFileEntry, ImportError> {
        await importOneFile(
            spaceID: spaceID,
            sourceURL: sourceURL,
            displayName: displayName,
            sourceAccount: sourceAccount,
            sourceAccountNameOverride: sourceAccountNameOverride,
            persistManifestAfter: true
        )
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
        let values = try? sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        if values?.isRegularFile == false {
            return .failure(.unreadable)
        }
        if let size = values?.fileSize, Int64(size) > Self.maxFileSize {
            return .failure(.tooLarge)
        }
        return await importEntry(
            spaceID: spaceID,
            displayName: displayName,
            sourceAccount: sourceAccount,
            sourceAccountNameOverride: sourceAccountNameOverride,
            payload: .file(
                sourceURL: sourceURL,
                expectedSize: Int64(values?.fileSize ?? 0)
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
        guard let actingAccount, canUse(spaceID: spaceID, accountID: actingAccount.id) else {
            return .failure(.notBound)
        }
        guard Int64(data.count) <= Self.maxFileSize else { return .failure(.tooLarge) }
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
    /// byte movement (stream copy / data write, both fsynced) and
    /// the text-summary read run off the main actor; the main
    /// actor only does the cheap bookkeeping (name allocation,
    /// entry append, and -- when `persistManifestAfter` is true --
    /// the single manifest persist). With
    /// `persistManifestAfter: false` the caller owns that persist
    /// and the degraded-flag clearing that follows it.
    private func importEntry(
        spaceID: UUID,
        displayName: String,
        sourceAccount: Account?,
        sourceAccountNameOverride: String?,
        payload: ImportPayload,
        persistManifestAfter: Bool
    ) async -> Result<SharedFileEntry, ImportError> {
        // Blocked index / degraded manifest: importing would
        // persist an entry list that erases unreadable on-disk
        // state. Refuse before copying any bytes.
        guard !isIndexBlocked, !degradedSpaceIDs.contains(spaceID) else {
            saveError = "save_failed"
            return .failure(.saveFailed)
        }
        guard space(id: spaceID) != nil,
              !deletedSpaceIDs.contains(spaceID) else {
            return .failure(.unreadable)
        }
        guard (entriesBySpace[spaceID]?.count ?? 0) < Self.maxEntriesPerSpace else {
            return .failure(.spaceFull)
        }
        let cleanName = Self.sanitizedFileName(displayName)
        let ext = (cleanName as NSString).pathExtension
        let entryID = UUID()
        let storedName = ext.isEmpty
            ? entryID.uuidString
            : "\(entryID.uuidString).\(ext.lowercased())"
        let destination = filesDirectory(spaceID).appendingPathComponent(storedName)
        do {
            try fileManager.createDirectory(
                at: filesDirectory(spaceID),
                withIntermediateDirectories: true
            )
        } catch {
            return .failure(.saveFailed)
        }

        let mime = Self.mimeType(forFileName: cleanName)
        let kind = SharedFileKind.detect(fileName: cleanName, mimeType: mime)
        importProgressGeneration &+= 1
        let progressGeneration = importProgressGeneration
        importProgressReporter.begin(name: cleanName)
        let writtenSize: Int64?
        switch payload {
        case .file(let sourceURL, let expectedSize):
            writtenSize = await Self.copyFile(
                from: sourceURL,
                to: destination,
                expectedSize: expectedSize
            ) { [weak self] fraction in
                Task { @MainActor in
                    guard let self,
                          self.importProgressGeneration
                            == progressGeneration else {
                        return
                    }
                    self.importProgressReporter.update(fraction)
                }
            }
        case .data(let data):
            writtenSize = await Self.writeData(data, to: destination)
        }
        if importProgressGeneration == progressGeneration {
            importProgressReporter.finish()
        }
        guard let writtenSize else {
            await Self.removeFileDetached(destination)
            return .failure(.unreadable)
        }
        guard writtenSize <= Self.maxFileSize else {
            await Self.removeFileDetached(destination)
            return .failure(.tooLarge)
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
        guard space(id: spaceID) != nil,
              !deletedSpaceIDs.contains(spaceID) else {
            await Self.removeFileDetached(destination)
            return .failure(.saveFailed)
        }
        guard (entriesBySpace[spaceID]?.count ?? 0) < Self.maxEntriesPerSpace,
              !(entriesBySpace[spaceID] ?? []).contains(
                  where: { $0.id == entryID }
              ) else {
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
            guard persistManifest(spaceID: spaceID) else {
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
        await Task.detached(priority: .userInitiated) { () -> Int64? in
            do {
                try data.write(to: destination, options: [])
                let handle = try FileHandle(forWritingTo: destination)
                do {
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
        }.value
    }

    /// Best-effort removal of a (potentially large) failed-import
    /// file off the main actor.
    private nonisolated static func removeFileDetached(_ url: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }.value
    }

    /// Pasted clipboard text becomes a .txt entry, or .json when the
    /// text parses as JSON (reference behavior).
    func importPastedText(
        spaceID: UUID,
        text: String,
        actingAccount: Account?
    ) async -> Result<SharedFileEntry, ImportError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.unreadable) }
        let isJSON = (try? JSONSerialization.jsonObject(
            with: Data(trimmed.utf8)
        )) != nil
        let stamp = Self.fileNameTimestamp()
        let name = isJSON ? "pasted-\(stamp).json" : "pasted-\(stamp).txt"
        return await importData(
            spaceID: spaceID,
            data: Data(text.utf8),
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
        await Task.detached(priority: .userInitiated) { () -> Int64? in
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
            progress(1)
            return total
        }.value
    }

    // MARK: Entry mutations

    @discardableResult
    func renameEntry(spaceID: UUID, entryID: UUID, name: String) -> Bool {
        let clean = Self.sanitizedFileName(name)
        guard !clean.isEmpty, space(id: spaceID) != nil,
              var entries = entriesBySpace[spaceID],
              let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return false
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
        if persistManifest(spaceID: spaceID) { return true }
        entries[index].fileName = old
        entries[index].kind = oldKind
        entriesBySpace[spaceID] = entries
        return false
    }

    func deleteEntry(spaceID: UUID, entryID: UUID) {
        guard space(id: spaceID) != nil,
              var entries = entriesBySpace[spaceID],
              let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return
        }
        let entry = entries.remove(at: index)
        entriesBySpace[spaceID] = entries
        guard persistManifest(spaceID: spaceID) else {
            // Manifest still lists the entry: keep the file and
            // restore the in-memory list.
            var restored = entries
            restored.insert(entry, at: min(index, restored.count))
            entriesBySpace[spaceID] = restored
            return
        }
        try? fileManager.removeItem(at: fileURL(spaceID: spaceID, entry: entry))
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

    /// Builds the feed payload with the file reads, ZIP
    /// assembly (up to 64MB in memory) and staging copy run in a
    /// detached task instead of blocking the main thread. Only the
    /// cheap snapshot of space/entries/paths happens on the main
    /// actor; everything handed to the detached task is a Sendable
    /// value, so later store mutations cannot race the build.
    func prepareFeedPayloadAsync(
        spaceID: UUID,
        entryIDs: [UUID],
        handoffPrompt: String
    ) async -> FeedPayload? {
        guard let job = feedPayloadJob(
            spaceID: spaceID, entryIDs: entryIDs, handoffPrompt: handoffPrompt
        ) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.buildFeedPayload(job)
        }.value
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
        guard let space = self.space(id: spaceID) else { return nil }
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

        // Multi-file bundle. The zip is assembled in memory, so cap
        // the bundle well below the per-file storage limit; larger
        // selections should be fed one file at a time.
        let bundleCap: Int64 = 64 * 1024 * 1024
        guard selected.allSatisfy({ $0.size >= 0 }) else { return nil }
        let declaredTotal = Self.saturatingTotal(selected.map(\.size))
        guard declaredTotal <= bundleCap else { return nil }
        var zipEntries: [(path: String, data: Data)] = []
        zipEntries.reserveCapacity(job.files.count + 2)
        var manifestEntries: [[String: Any]] = []
        manifestEntries.reserveCapacity(job.files.count)
        var usedNames: Set<String> = []
        usedNames.reserveCapacity(job.files.count)
        var total: Int64 = 0
        for file in job.files {
            // All-or-nothing: a missing/unreadable/changed source
            // fails the whole bundle instead of silently shipping
            // a partial one under a complete-looking manifest.
            // Pre-check the on-disk size against the recorded size
            // and the remaining bundle cap *before* reading, so a
            // replaced/oversized file never lands in memory first
            // and only then fails the size check.
            guard file.entry.size >= 0,
                  file.entry.size <= bundleCap - total,
                  let attributes = try? fm.attributesOfItem(
                      atPath: file.url.path
                  ),
                  let actualSize = attributes[.size] as? NSNumber,
                  actualSize.int64Value == file.entry.size,
                  let data = try? Data(contentsOf: file.url),
                  Int64(data.count) == file.entry.size else {
                return nil
            }
            total += Int64(data.count)
            guard total <= bundleCap else { return nil }
            // Same display names get distinct archive paths so no
            // entry's bytes can stand in for another's; the
            // manifest records the actual path and size shipped.
            let path = uniqueZipPath(
                fileName: file.entry.fileName,
                usedNames: &usedNames
            )
            zipEntries.append((path: path, data: data))
            manifestEntries.append([
                "id": file.entry.id.uuidString,
                "name": file.entry.fileName,
                "kind": file.entry.kind.rawValue,
                "size": NSNumber(value: data.count),
                "summary": file.entry.summary,
                "sourceAccountName": sanitizedSourceAccountName(file.entry.sourceAccountName),
                "file": path
            ])
        }
        guard zipEntries.count == job.files.count, !zipEntries.isEmpty else {
            return nil
        }
        let manifest: [String: Any] = [
            "version": 1,
            "space": space.name,
            "exportedAt": exportISO8601Formatter.string(from: Date()),
            "entries": manifestEntries
        ]
        guard let manifestData = try? JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return nil
        }
        zipEntries.insert((path: Self.manifestFileName, data: manifestData), at: 0)
        zipEntries.append((
            path: "README_HANDOFF.txt",
            data: Data(job.handoffPrompt.utf8)
        ))
        guard let zipData = ZipArchive.makeStoredZip(entries: zipEntries) else {
            return nil
        }
        let bundleName = "\(sanitizedFileName(space.name))-bundle.zip"
        let staged = stageDataForManualPick(
            data: zipData,
            displayName: bundleName,
            in: job.manualPickDirectory
        )
        // Over the in-page cap, the staged bundle is the only
        // delivery path; a payload with neither data nor a staged
        // file must not be reported as a (too-large) success.
        guard staged != nil || Int64(zipData.count) <= maxFeedSize else {
            return nil
        }
        return FeedPayload(
            fileName: bundleName,
            mimeType: "application/zip",
            data: Int64(zipData.count) <= maxFeedSize ? zipData : nil,
            stagedURL: staged,
            totalSize: Int64(zipData.count)
        )
    }

    /// Pure path, cached: init used to resolve this (search
    /// path + createDirectory + setResourceValues syscalls)
    /// just to prune staged copies. Creation and the
    /// backup-exclusion flag now happen in
    /// ensureManualPickDirectory, called by the staging entry
    /// points that actually write there; pruning a directory
    /// that does not exist yet is already a no-op.
    private static var cachedManualPickDirectory: URL?
    private var manualPickDirectory: URL {
        if let cached = Self.cachedManualPickDirectory {
            return cached
        }
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = documents.appendingPathComponent("SharedSpaceFeed", isDirectory: true)
        Self.cachedManualPickDirectory = dir
        return dir
    }

    private nonisolated static func ensureManualPickDirectory(
        _ directory: URL
    ) {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        // Staged copies are transient manual-pick aids, not
        // user documents: keep them out of iCloud/device
        // backups.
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
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        var staged: [(url: URL, modified: Date)] = []
        for name in names {
            let url = directory.appendingPathComponent(name)
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            guard (attributes?[.type] as? FileAttributeType) == .typeRegular else {
                continue
            }
            let modified = (attributes?[.modificationDate] as? Date) ?? .distantPast
            staged.append((url, modified))
        }
        staged.sort { $0.modified > $1.modified }
        for (index, item) in staged.enumerated()
        where index >= 20 || item.modified < cutoff {
            try? fm.removeItem(at: item.url)
        }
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
        let destination = uniqueStageDestination(
            displayName: displayName,
            in: directory
        )
        do {
            try fm.copyItem(at: sourceURL, to: destination)
            excludeFromBackup(destination)
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: destination.path)
            return destination
        } catch {
            return nil
        }
    }

    private nonisolated static func stageDataForManualPick(
        data: Data,
        displayName: String,
        in directory: URL
    ) -> URL? {
        ensureManualPickDirectory(directory)
        pruneStagedCopies(in: directory)
        let destination = uniqueStageDestination(
            displayName: displayName,
            in: directory
        )
        do {
            try data.write(
                to: destination,
                options: [.atomic, .completeFileProtection])
            excludeFromBackup(destination)
            return destination
        } catch {
            return nil
        }
    }

    // MARK: .musespace.zip export / import

    /// Exports the whole space as `<name>.musespace.zip`
    /// (manifest.json + files/…), staged for the share sheet.
    /// Streaming up to 512MB of files into the staged ZIP runs
    /// in a detached task instead of blocking the main thread.
    /// Only the cheap snapshot of space/entries/paths happens
    /// on the main actor; everything handed over is a Sendable
    /// value.
    ///
    /// Export is gated here, not just in the UI: the acting
    /// account must be bound (`canUse`), except for an orphaned
    /// space whose bound accounts are all deleted, where export
    /// is the recovery path. A locked space exports nothing,
    /// whoever asks.
    func exportSpaceZipAsync(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: Set<UUID>
    ) async -> URL? {
        guard let job = exportJob(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs
        ) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.buildExportZip(job)
        }.value
    }

    private struct ExportJob: Sendable {
        var space: SharedSpace
        var files: [EntryFile]
        var manualPickDirectory: URL
    }

    private func exportJob(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: Set<UUID>
    ) -> ExportJob? {
        // Locked (a bound account exists but is not acting) and
        // missing spaces export nothing; usable and orphaned
        // (recovery) spaces may export.
        switch accessLevel(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs
        ) {
        case .usable, .orphaned:
            break
        case .locked, .missing:
            return nil
        }
        guard let space = self.space(id: spaceID) else { return nil }
        // A degraded space's entry list is unknown, not empty:
        // exporting it would stage a complete-looking archive
        // with none of the files. Refuse until the user runs
        // recoverDegradedSpace (corrupt copy archived aside).
        guard !degradedSpaceIDs.contains(spaceID) else { return nil }
        let spaceEntries = entries(for: spaceID)
        // Export cap (matches the import cap, so an export always
        // re-imports); oversized spaces export via per-file
        // sharing instead.
        guard Self.saturatingTotal(spaceEntries.map(\.size)) <= Self.maxArchiveFileTotal else {
            return nil
        }
        return ExportJob(
            space: space,
            files: spaceEntries.map {
                EntryFile(entry: $0, url: fileURL(spaceID: spaceID, entry: $0))
            },
            manualPickDirectory: manualPickDirectory
        )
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
    private nonisolated static func buildExportZip(_ job: ExportJob) -> URL? {
        let space = job.space
        // All-or-nothing: every entry in the space must land in the
        // archive at its recorded size, under a path no sibling
        // shares, or the export fails outright. A partial archive
        // under a complete-looking manifest is never staged.
        let exportCap: Int64 = maxArchiveFileTotal
        var fileEntries: [(path: String, url: URL, size: Int64)] = []
        fileEntries.reserveCapacity(job.files.count)
        var manifestEntries: [[String: Any]] = []
        manifestEntries.reserveCapacity(job.files.count)
        var usedNames: Set<String> = []
        usedNames.reserveCapacity(job.files.count)
        var total: Int64 = 0
        for file in job.files {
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
                return nil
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
                "createdAt": exportISO8601Formatter.string(from: file.entry.createdAt),
                "file": path
            ])
        }
        guard fileEntries.count == job.files.count else { return nil }
        let manifest: [String: Any] = [
            "version": 1,
            "kind": "musespace",
            "space": [
                "name": space.name,
                "colorHex": space.colorHex,
                "createdAt": exportISO8601Formatter.string(from: space.createdAt)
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
            return nil
        }
        var zipEntries: [(path: String, source: StoredZipSource)] = []
        zipEntries.reserveCapacity(fileEntries.count + 1)
        zipEntries.append((path: Self.manifestFileName, source: .data(manifestData)))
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
        let fm = FileManager.default
        let tmp = job.manualPickDirectory
            .appendingPathComponent(".export-\(UUID().uuidString).tmp")
        guard streamStoredZip(entries: zipEntries, to: tmp) else {
            try? fm.removeItem(at: tmp)
            return nil
        }
        excludeFromBackup(tmp)
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: tmp.path)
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
                return destination
            } catch {
                if !fm.fileExists(atPath: tmp.path) { return nil }
            }
        }
        try? fm.removeItem(at: tmp)
        return nil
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
            // Same duplicate-path + write-side path validation
            // as ZipArchive's writer (68 audit P3).
            guard ZipArchive.isValidEntryPath(entry.path),
                  seenPaths.insert(entry.path.lowercased()).inserted else {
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
                let nameBytes = [UInt8](entry.path.utf8)
                let size: Int64
                switch entry.source {
                case .data(let data):
                    size = Int64(data.count)
                case .file(_, let expectedSize):
                    size = expectedSize
                }
                guard !nameBytes.isEmpty, nameBytes.count <= 512,
                      size >= 0, size <= 256 * 1024 * 1024,
                      offset <= Int64(UInt32.max) - 30
                          - Int64(nameBytes.count) - size else {
                    return false
                }
                let localOffset = offset
                var header = Data()
                header.reserveCapacity(30 + nameBytes.count)
                ZipArchive.appendUInt32(&header, 0x0403_4B50) // local file header
                ZipArchive.appendUInt16(&header, 20)          // version needed
                ZipArchive.appendUInt16(&header, 0x0800)      // UTF-8 filename flag
                ZipArchive.appendUInt16(&header, 0)           // stored
                ZipArchive.appendUInt16(&header, dosTime)
                ZipArchive.appendUInt16(&header, dosDate)
                ZipArchive.appendUInt32(&header, 0)           // CRC, patched below
                ZipArchive.appendUInt32(&header, UInt32(size))
                ZipArchive.appendUInt32(&header, UInt32(size))
                ZipArchive.appendUInt16(&header, UInt16(nameBytes.count))
                ZipArchive.appendUInt16(&header, 0)           // extra length
                header.append(contentsOf: nameBytes)
                try writer.write(contentsOf: header)
                offset += Int64(header.count)

                var crc: UInt32 = 0xFFFF_FFFF
                switch entry.source {
                case .data(let data):
                    crc = ZipArchive.crc32Update(crc, data)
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
                            let chunk = try reader.read(upToCount: 1 << 20) ?? Data()
                            if chunk.isEmpty { break }
                            copied += Int64(chunk.count)
                            guard copied <= expectedSize else {
                                try? reader.close()
                                return false
                            }
                            crc = ZipArchive.crc32Update(crc, chunk)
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
                ZipArchive.appendUInt32(&crcBytes, crc)
                try writer.seek(toOffset: UInt64(localOffset + 14))
                try writer.write(contentsOf: crcBytes)
                try writer.seek(toOffset: UInt64(offset))

                ZipArchive.appendUInt32(&central, 0x0201_4B50) // central directory
                ZipArchive.appendUInt16(&central, 20)          // version made by
                ZipArchive.appendUInt16(&central, 20)          // version needed
                ZipArchive.appendUInt16(&central, 0x0800)
                ZipArchive.appendUInt16(&central, 0)
                ZipArchive.appendUInt16(&central, dosTime)
                ZipArchive.appendUInt16(&central, dosDate)
                ZipArchive.appendUInt32(&central, crc)
                ZipArchive.appendUInt32(&central, UInt32(size))
                ZipArchive.appendUInt32(&central, UInt32(size))
                ZipArchive.appendUInt16(&central, UInt16(nameBytes.count))
                ZipArchive.appendUInt16(&central, 0) // extra
                ZipArchive.appendUInt16(&central, 0) // comment
                ZipArchive.appendUInt16(&central, 0) // disk number
                ZipArchive.appendUInt16(&central, 0) // internal attributes
                ZipArchive.appendUInt32(&central, 0) // external attributes
                ZipArchive.appendUInt32(&central, UInt32(localOffset))
                central.append(contentsOf: nameBytes)
            }
            let centralOffset = offset
            guard centralOffset <= Int64(UInt32.max) - Int64(central.count) - 22 else {
                return false
            }
            try writer.write(contentsOf: central)
            var end = Data()
            end.reserveCapacity(22)
            ZipArchive.appendUInt32(&end, 0x0605_4B50) // end of central directory
            ZipArchive.appendUInt16(&end, 0)
            ZipArchive.appendUInt16(&end, 0)
            ZipArchive.appendUInt16(&end, UInt16(entries.count))
            ZipArchive.appendUInt16(&end, UInt16(entries.count))
            ZipArchive.appendUInt32(&end, UInt32(central.count))
            ZipArchive.appendUInt32(&end, UInt32(centralOffset))
            ZipArchive.appendUInt16(&end, 0) // comment length
            try writer.write(contentsOf: end)
        } catch {
            return false
        }
        return true
    }

    // CRC-32: ZipArchive.crc32Update (63: the duplicate
    // table/implementation that lived here is deleted).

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
            try? FileManager.default.removeItem(at: stagingDirectory)
        }
    }

    enum SpaceImportError: Error, Equatable {
        case invalidArchive
        case tooLarge
        case missingFiles
        case saveFailed
    }

    /// Root for per-import staging directories (archive copy plus
    /// spilled entry files). Under the temporary directory, so the
    /// system reclaims it if the app dies mid-import; stale
    /// directories are also pruned at launch.
    private nonisolated static var importStagingRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedSpaceImportStaging", isDirectory: true)
    }

    /// Deletes import staging directories older than a day. A
    /// pending import cannot outlive the process (its sheet is
    /// gone after relaunch), so anything that old is orphaned.
    private nonisolated static func pruneImportStaging() {
        let fm = FileManager.default
        let root = importStagingRoot
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for name in names {
            let url = root.appendingPathComponent(name)
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            let modified = (attributes?[.modificationDate] as? Date) ?? .distantPast
            if modified < cutoff {
                try? fm.removeItem(at: url)
            }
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

    /// Parses and validates an archive without committing
    /// anything. Limits: entries ≤500, single ≤256MB, file
    /// total ≤256MB plus a manifest ≤8MB counted separately.
    /// Extraction is streamed entry-by-entry into staging
    /// files (`ZipArchive.extractToDirectory`): peak memory is
    /// one chunk, never the whole extracted archive. Zip-slip
    /// rejected, referenced files must all be present, no two
    /// manifest entries may resolve to the same archive file,
    /// and a declared manifest size must match the actual
    /// bytes. Any failure removes the whole staging directory.
    nonisolated static func parseSpaceArchive(url: URL) -> Result<PendingSpaceImport, SpaceImportError> {
        let fm = FileManager.default
        let staging = importStagingRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let extractedDir = staging.appendingPathComponent(
            "files", isDirectory: true
        )
        do {
            try fm.createDirectory(
                at: extractedDir, withIntermediateDirectories: true
            )
        } catch {
            return .failure(.saveFailed)
        }
        var keepStaging = false
        defer {
            if !keepStaging {
                try? fm.removeItem(at: staging)
            }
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
        guard let data = try? Data(
            contentsOf: archiveURL, options: [.mappedIfSafe]
        ) else {
            return .failure(.invalidArchive)
        }
        var limits = ZipArchive.ReadLimits()
        limits.maxTotalSize = Int(maxArchiveFileTotal)
            + 8 * 1024 * 1024
        limits.maxEntrySize = Int(maxFileSize)
        let archive: [ZipArchive.ExtractedEntry]
        switch ZipArchive.extractToDirectory(
            data: data, limits: limits, directory: extractedDir
        ) {
        case .success(let entries):
            archive = entries
        case .failure(.tooLarge):
            return .failure(.tooLarge)
        case .failure(.invalid):
            return .failure(.invalidArchive)
        }
        // Archive copy no longer needed once entries are staged.
        try? fm.removeItem(at: archiveURL)
        guard archive.count <= 501 else { return .failure(.tooLarge) }
        // Duplicate archive paths (incl. case-folded) and
        // multiple manifests are ambiguous: which bytes a
        // manifest entry means must never be a coin flip.
        var seenArchivePaths: Set<String> = []
        for entry in archive {
            guard seenArchivePaths.insert(
                entry.path.lowercased()
            ).inserted else {
                return .failure(.invalidArchive)
            }
        }
        // Root path only (57 P2): a user file stored as
        // files/manifest.json used to count as a second
        // manifest and the whole import self-rejected; a
        // nested manifest must never be adopted either.
        let manifestEntries = archive.filter {
            $0.path == Self.manifestFileName
        }
        guard manifestEntries.count == 1,
              let manifestEntry = manifestEntries.first, manifestEntry.size <= 8 * 1024 * 1024,
              let manifestData = ZipArchive.readBounded(
                  url: manifestEntry.url, limit: 8 * 1024 * 1024
              ),
              let root = try? JSONSerialization.jsonObject(
                  with: manifestData
              ) as? [String: Any]
        else {
            return .failure(.invalidArchive)
        }
        var total: Int64 = 0
        for entry in archive {
            if entry.path.split(separator: "/").contains("..")
                || entry.path.contains("\\")
                || entry.path.hasPrefix("/") {
                return .failure(.invalidArchive)
            }
            if entry.size > maxFileSize {
                return .failure(.tooLarge)
            }
            if entry.path != manifestEntry.path {
                // Saturating add: entry sizes are capped, but a
                // hostile manifest must never overflow the total.
                let (sum, overflow) = total.addingReportingOverflow(
                    entry.size
                )
                if overflow || sum > maxArchiveFileTotal {
                    return .failure(.tooLarge)
                }
                total = sum
            }
        }
        let spaceObject = root["space"] as? [String: Any]
        let suggestedName = (spaceObject?["name"] as? String)
            ?? (root["name"] as? String)
            ?? "Shared Space"
        let colorHex = Account.validatedColorHex(
            spaceObject?["colorHex"] as? String,
            fallback: AccountPalette.colors[4]
        )
        let rawEntries = (root["entries"] as? [[String: Any]])
            ?? (root["items"] as? [[String: Any]])
            ?? (root["files"] as? [[String: Any]])
            ?? []
        guard rawEntries.count <= maxEntriesPerSpace else {
            return .failure(.tooLarge)
        }
        var byPath: [String: ZipArchive.ExtractedEntry] = [:]
        byPath.reserveCapacity(archive.count)
        for entry in archive where byPath[entry.path] == nil {
            byPath[entry.path] = entry
        }
        var files: [(displayName: String, url: URL, size: Int64, summary: String, sourceAccountName: String?)] = []
        files.reserveCapacity(rawEntries.count)
        var resolvedPaths: Set<String> = []
        resolvedPaths.reserveCapacity(rawEntries.count)
        var seenRawIDs: Set<String> = []
        for raw in rawEntries {
            // Entry IDs are remapped on commit, but a
            // manifest carrying duplicate IDs is corrupt/
            // tampered and must not import as if valid.
            if let rawID = raw["id"] as? String, !rawID.isEmpty {
                guard seenRawIDs.insert(
                    rawID.lowercased()
                ).inserted else {
                    return .failure(.invalidArchive)
                }
            }
            let name = (raw["name"] as? String) ?? (raw["title"] as? String) ?? ""
            let filePath = (raw["file"] as? String) ?? (raw["path"] as? String) ?? ""
            guard !name.isEmpty, !filePath.isEmpty,
                  !filePath.split(separator: "/").contains(".."),
                  !filePath.contains("\\"),
                  !filePath.hasPrefix("/") else {
                return .failure(.invalidArchive)
            }
            let resolvedPath: String
            if byPath[filePath] != nil {
                resolvedPath = filePath
            } else if (filePath as NSString).lastPathComponent == filePath,
                      byPath["files/\(filePath)"] != nil {
                resolvedPath = "files/\(filePath)"
            } else {
                return .failure(.missingFiles)
            }
            guard resolvedPath != Self.manifestFileName,
                  resolvedPaths.insert(
                      resolvedPath.lowercased()
                  ).inserted,
                  let extracted = byPath[resolvedPath] else {
                return .failure(.invalidArchive)
            }
            if let declaredSize = raw["size"] as? NSNumber,
               declaredSize.int64Value != extracted.size {
                return .failure(.invalidArchive)
            }
            files.append((
                displayName: sanitizedFileName(name),
                url: extracted.url,
                size: extracted.size,
                summary: String(
                    ((raw["summary"] as? String) ?? "").prefix(500)
                ),
                sourceAccountName: {
                    let sanitized = sanitizedSourceAccountName(
                        raw["sourceAccountName"] as? String
                    )
                    return sanitized.isEmpty ? nil : sanitized
                }()
            ))
        }
        keepStaging = true
        return .success(PendingSpaceImport(
            suggestedName: String(suggestedName.prefix(32)),
            colorHex: colorHex,
            files: files,
            stagingDirectory: staging
        ))
    }

    /// Commits a parsed import as a brand-new space with the binding
    /// the user just selected. Rolls back completely on failure:
    /// the half-built space is deleted, and the staging files are
    /// kept so the user can retry from the same sheet. Only a
    /// successful commit discards the staging directory.
    func commitSpaceImport(
        _ pending: PendingSpaceImport,
        name: String,
        boundAccounts: [SharedSpace.BoundAccount]
    ) async -> Result<SharedSpace, SpaceImportError> {
        guard let space = createSpace(
            name: name,
            colorHex: pending.colorHex,
            boundAccounts: boundAccounts
        ) else {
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
        // trusting the archive's summary field.
        for file in pending.files {
            // Space deleted mid-commit: stop, keep staging
            // for retry, never persist into a recreated dir.
            guard self.space(id: space.id) != nil,
                  !deletedSpaceIDs.contains(space.id) else {
                return .failure(.saveFailed)
            }
            // The staged bytes must still be exactly what parsing
            // validated; a truncated staging file fails the whole
            // import instead of landing as a short entry.
            let attributes = try? fileManager.attributesOfItem(atPath: file.url.path)
            guard let actualSize = attributes?[.size] as? NSNumber,
                  actualSize.int64Value == file.size else {
                deleteSpace(id: space.id)
                return .failure(.saveFailed)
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
                continue
            case .success, .failure:
                // A short copy (staging changed under the commit)
                // is a failed import, not a smaller entry.
                deleteSpace(id: space.id)
                return .failure(.saveFailed)
            }
        }
        guard self.space(id: space.id) != nil,
              !deletedSpaceIDs.contains(space.id) else {
            return .failure(.saveFailed)
        }
        if !pending.files.isEmpty, !persistManifest(spaceID: space.id) {
            deleteSpace(id: space.id)
            return .failure(.saveFailed)
        }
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
        while usedNames.contains(candidate.lowercased()) {
            let ext = (clean as NSString).pathExtension
            let stem = (clean as NSString).deletingPathExtension
            candidate = ext.isEmpty
                ? "\(stem) (\(index))"
                : "\(stem) (\(index)).\(ext)"
            index += 1
        }
        usedNames.insert(candidate.lowercased())
        return "files/\(candidate)"
    }

    /// Strips path separators and control characters so a display name
    /// can never traverse out of its directory.
    nonisolated static func sanitizedFileName(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:"))
            .joined(separator: "_")
        // Bidi overrides/isolates and directional marks too
        // (63, same set as BrowserWebView.sanitizedFileName):
        // "invoice\u{202E}fdp.exe" must not display as a
        // different extension in Files / the share sheet.
        let bidiControls: Set<UInt32> = [
            0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C,
            0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
            0xFEFF,
        ]
        name = name.unicodeScalars
            .filter {
                !CharacterSet.controlCharacters.contains($0)
                    && !bidiControls.contains($0.value)
            }
            .map { Character($0) }
            .reduce(into: "") { $0.append($1) }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        if name.isEmpty { name = "file" }
        if name.count > 120 {
            // Truncate the extension too (57 P2): a 500-char
            // "extension" survived whole and the result blew
            // past the cap / filesystem limits downstream.
            let ext = String(
                (name as NSString).pathExtension.prefix(16)
            )
            let stem = String((name as NSString).deletingPathExtension.prefix(100))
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
