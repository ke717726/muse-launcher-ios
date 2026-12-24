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

/// Result of a feed attempt, handed back to the UI for feedback and
/// manual fallback. Feeding only attaches the file; it never sends.
enum SharedFeedOutcome: Equatable {
    /// The page accepted the attachment via the injected script.
    case attached
    /// Payload over the in-page feed limit; staged for manual picking.
    case tooLarge(stagedURL: URL?)
    /// The script could not attach; staged for manual picking/sharing.
    case failed(stagedURL: URL?)
    /// Binding validation refused the feed (account not bound).
    case notBound
    /// Nothing to feed / source file missing.
    case unavailable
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
    @Published private(set) var isEnabled: Bool = true
    @Published var saveError: String?
    /// Import progress 0...1 while copying, nil when idle.
    @Published private(set) var importProgress: Double?
    @Published private(set) var importingName: String?

    /// Reference-design cap for a single stored file.
    nonisolated static let maxFileSize: Int64 = 256 * 1024 * 1024
    /// In-page JS feed cap (base64 through evaluateJavaScript).
    nonisolated static let maxFeedSize: Int64 = 10 * 1024 * 1024
    static let maxSpaces = 100
    static let maxEntriesPerSpace = 500

    private let fileManager = FileManager.default

    private var rootDirectory: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("SharedSpace", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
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
        load()
        // Staged feed/export copies live in Documents (visible in
        // Files) for manual picking; they are not an archive.
        // Prune stale ones at launch so sensitive file copies do
        // not accumulate indefinitely.
        Self.pruneStagedCopies(in: manualPickDirectory)
    }

    // MARK: Loading

    private struct IndexFile: Codable {
        var version: Int
        var enabled: Bool
        var spaces: [SharedSpace]
    }

    private struct ManifestFile: Codable {
        var version: Int
        var spaceID: UUID
        var entries: [SharedFileEntry]
    }

    private static func jsonEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static func jsonDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func load() {
        let index = readJSON(IndexFile.self, from: indexFileURL)
            ?? readJSON(IndexFile.self, from: indexFileURL.appendingPathExtension("bak"))
        guard let index else { return }
        isEnabled = index.enabled
        spaces = Array(index.spaces.prefix(Self.maxSpaces))
        for space in spaces {
            if let manifest = readJSON(ManifestFile.self, from: manifestFileURL(space.id))
                ?? readJSON(ManifestFile.self,
                            from: manifestFileURL(space.id).appendingPathExtension("bak")) {
                entriesBySpace[space.id] = Array(
                    manifest.entries.prefix(Self.maxEntriesPerSpace)
                )
            } else if fileManager.fileExists(atPath: manifestFileURL(space.id).path) {
                // Manifest present but unreadable: keep the space and
                // its files, flag it, never wipe anything at launch.
                entriesBySpace[space.id] = []
                degradedSpaceIDs.insert(space.id)
            } else {
                entriesBySpace[space.id] = []
            }
        }
    }

    private func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        if let size = attributes?[.size] as? NSNumber,
           size.intValue > 16 * 1024 * 1024 {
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
    private func writeJSON<T: Codable>(_ value: T, to url: URL) -> Bool {
        guard let data = try? Self.jsonEncoder().encode(value) else { return false }
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: url.path) {
                if readJSON(T.self, from: url) != nil,
                   let committed = try? Data(contentsOf: url) {
                    try atomicWrite(committed, to: url.appendingPathExtension("bak"))
                } else {
                    let stamp = Int(Date().timeIntervalSince1970)
                    let archive = url.appendingPathExtension(
                        "corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
                    )
                    try fileManager.copyItem(at: url, to: archive)
                }
            }
            try atomicWrite(data, to: url)
            return true
        } catch {
            return false
        }
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            try data.write(to: tmp, options: [])
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.synchronize()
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

    @discardableResult
    private func persistIndex() -> Bool {
        let ok = writeJSON(
            IndexFile(version: 1, enabled: isEnabled, spaces: spaces),
            to: indexFileURL
        )
        if !ok { saveError = "save_failed" }
        return ok
    }

    @discardableResult
    private func persistManifest(spaceID: UUID) -> Bool {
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
        isEnabled = enabled
        persistIndex()
    }

    // MARK: Space management

    func space(id: UUID) -> SharedSpace? {
        spaces.first { $0.id == id }
    }

    func entries(for spaceID: UUID) -> [SharedFileEntry] {
        (entriesBySpace[spaceID] ?? []).sorted { $0.createdAt > $1.createdAt }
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
    ) -> SharedSpace? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32,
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
        guard persistIndex(), persistManifest(spaceID: space.id) else {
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
        spaces.removeAll { $0.id == id }
        entriesBySpace.removeValue(forKey: id)
        degradedSpaceIDs.remove(id)
        persistIndex()
        try? fileManager.removeItem(at: spaceDirectory(id))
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
    func importFiles(
        spaceID: UUID,
        urls: [URL],
        actingAccount: Account?
    ) async -> Result<Int, ImportError> {
        guard let actingAccount, canUse(spaceID: spaceID, accountID: actingAccount.id) else {
            return .failure(.notBound)
        }
        var imported = 0
        for url in urls {
            let result = await importOneFile(
                spaceID: spaceID,
                sourceURL: url,
                displayName: url.lastPathComponent,
                sourceAccount: actingAccount
            )
            switch result {
            case .success:
                imported += 1
            case .failure(let error):
                if imported == 0 { return .failure(error) }
                // Partial success: keep what landed, report the count.
                return .success(imported)
            }
        }
        return .success(imported)
    }

    func importOneFile(
        spaceID: UUID,
        sourceURL: URL,
        displayName: String,
        sourceAccount: Account?,
        sourceAccountNameOverride: String? = nil
    ) async -> Result<SharedFileEntry, ImportError> {
        guard space(id: spaceID) != nil else { return .failure(.unreadable) }
        guard (entriesBySpace[spaceID]?.count ?? 0) < Self.maxEntriesPerSpace else {
            return .failure(.spaceFull)
        }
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

        importingName = cleanName
        importProgress = 0
        let expected = Int64(values?.fileSize ?? 0)
        let copied = await Self.copyFile(
            from: sourceURL,
            to: destination,
            expectedSize: expected
        ) { [weak self] fraction in
            Task { @MainActor in
                self?.importProgress = fraction
            }
        }
        importProgress = nil
        importingName = nil
        guard let copiedSize = copied else {
            try? fileManager.removeItem(at: destination)
            return .failure(.unreadable)
        }
        guard copiedSize <= Self.maxFileSize else {
            try? fileManager.removeItem(at: destination)
            return .failure(.tooLarge)
        }

        let mime = Self.mimeType(forFileName: cleanName)
        let entry = SharedFileEntry(
            id: entryID,
            fileName: uniqueDisplayName(cleanName, in: spaceID),
            storedFileName: storedName,
            size: copiedSize,
            kind: SharedFileKind.detect(fileName: cleanName, mimeType: mime),
            mimeType: mime,
            summary: Self.textSummary(fileURL: destination, kind: SharedFileKind.detect(fileName: cleanName, mimeType: mime)),
            sourceAccountID: sourceAccount?.id,
            // Snapshot the shareable name, never displayName: the
            // detected email/phone must not ride along into
            // manifests, feed bundles or exported zips.
            sourceAccountName: sourceAccount?.shareableName
                ?? sourceAccountNameOverride,
            createdAt: Date()
        )
        entriesBySpace[spaceID, default: []].append(entry)
        guard persistManifest(spaceID: spaceID) else {
            entriesBySpace[spaceID]?.removeAll { $0.id == entry.id }
            try? fileManager.removeItem(at: destination)
            return .failure(.saveFailed)
        }
        // Only a landed manifest rebuild clears the degraded flag;
        // clearing it before the write would let a failed import
        // present the space as healthy (and exportable as empty).
        degradedSpaceIDs.remove(spaceID)
        return .success(entry)
    }

    /// Imports in-memory data (photo library images, pasted text).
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
        let temp = fileManager.temporaryDirectory
            .appendingPathComponent("shared-import-\(UUID().uuidString)")
        do {
            try data.write(to: temp, options: [.atomic])
        } catch {
            return .failure(.saveFailed)
        }
        defer { try? fileManager.removeItem(at: temp) }
        return await importOneFile(
            spaceID: spaceID,
            sourceURL: temp,
            displayName: displayName,
            sourceAccount: actingAccount
        )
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
        guard !clean.isEmpty,
              var entries = entriesBySpace[spaceID],
              let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return false
        }
        let old = entries[index].fileName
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
        entriesBySpace[spaceID] = entries
        return false
    }

    func deleteEntry(spaceID: UUID, entryID: UUID) {
        guard var entries = entriesBySpace[spaceID],
              let index = entries.firstIndex(where: { $0.id == entryID }) else {
            return
        }
        let entry = entries.remove(at: index)
        entriesBySpace[spaceID] = entries
        persistManifest(spaceID: spaceID)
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

    /// Synchronous compatibility wrapper: the read/zip/stage work
    /// runs on the caller's actor. Prefer `prepareFeedPayloadAsync`,
    /// which moves it off the main thread.
    func prepareFeedPayload(
        spaceID: UUID,
        entryIDs: [UUID],
        handoffPrompt: String
    ) -> FeedPayload? {
        guard let job = feedPayloadJob(
            spaceID: spaceID, entryIDs: entryIDs, handoffPrompt: handoffPrompt
        ) else { return nil }
        return Self.buildFeedPayload(job)
    }

    /// Same payload as `prepareFeedPayload`, but the file reads, ZIP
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
        let declaredTotal = selected.reduce(Int64(0)) { $0 + $1.size }
        guard declaredTotal <= bundleCap else { return nil }
        var zipEntries: [(path: String, data: Data)] = []
        var manifestEntries: [[String: Any]] = []
        var usedNames: Set<String> = []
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
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "entries": manifestEntries
        ]
        guard let manifestData = try? JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return nil
        }
        zipEntries.insert((path: "manifest.json", data: manifestData), at: 0)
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

    private var manualPickDirectory: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        var dir = documents.appendingPathComponent("SharedSpaceFeed", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        // Staged copies are transient manual-pick aids, not user
        // documents: keep them out of iCloud/device backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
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
        pruneStagedCopies(in: directory)
        let destination = uniqueStageDestination(
            displayName: displayName,
            in: directory
        )
        do {
            try fm.copyItem(at: sourceURL, to: destination)
            excludeFromBackup(destination)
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
        pruneStagedCopies(in: directory)
        let destination = uniqueStageDestination(
            displayName: displayName,
            in: directory
        )
        do {
            try data.write(to: destination, options: [.atomic])
            excludeFromBackup(destination)
            return destination
        } catch {
            return nil
        }
    }

    // MARK: .musespace.zip export / import

    /// Exports the whole space as `<name>.musespace.zip`
    /// (manifest.json + files/…), staged for the share sheet.
    /// Synchronous compatibility wrapper: the read/zip/stage work
    /// runs on the caller's actor. Prefer `exportSpaceZipAsync`,
    /// which moves it off the main thread.
    ///
    /// Export is gated here, not just in the UI: the acting account
    /// must be bound (`canUse`), except for an orphaned space whose
    /// bound accounts are all deleted, where export is the recovery
    /// path. A locked space exports nothing, whoever asks.
    func exportSpaceZip(
        spaceID: UUID,
        actingAccountID: UUID?,
        liveAccountIDs: Set<UUID>
    ) -> URL? {
        guard let job = exportJob(
            spaceID: spaceID,
            actingAccountID: actingAccountID,
            liveAccountIDs: liveAccountIDs
        ) else { return nil }
        return Self.buildExportZip(job)
    }

    /// Same export as `exportSpaceZip` (including the acting-account
    /// gate), but reading up to 512MB of files, assembling the ZIP
    /// and staging it run in a detached task instead of blocking
    /// the main thread. Only the cheap snapshot of
    /// space/entries/paths happens on the main actor; everything
    /// handed over is a Sendable value.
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
        guard let space = space(id: spaceID) else { return nil }
        // A degraded space's entry list is unknown, not empty:
        // exporting it would stage a complete-looking archive
        // with none of the files. Refuse until the manifest is
        // rebuilt by adding a file (corrupt copy archived aside).
        guard !degradedSpaceIDs.contains(spaceID) else { return nil }
        let spaceEntries = entries(for: spaceID)
        // In-memory zip assembly cap; oversized spaces export via
        // per-file sharing instead.
        guard spaceEntries.reduce(Int64(0), { $0 + $1.size }) <= 512 * 1024 * 1024 else {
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

    private nonisolated static func buildExportZip(_ job: ExportJob) -> URL? {
        let space = job.space
        // All-or-nothing: every entry in the space must land in the
        // archive at its recorded size, under a path no sibling
        // shares, or the export fails outright. A partial archive
        // under a complete-looking manifest is never staged.
        let exportCap: Int64 = 512 * 1024 * 1024
        var zipEntries: [(path: String, data: Data)] = []
        var manifestEntries: [[String: Any]] = []
        var usedNames: Set<String> = []
        var total: Int64 = 0
        for file in job.files {
            // Pre-check the on-disk size against the recorded size
            // and the remaining export cap *before* reading, so a
            // replaced/oversized file never lands in memory first
            // and only then fails the size check.
            guard file.entry.size >= 0,
                  file.entry.size <= exportCap - total,
                  let attributes = try? FileManager.default
                      .attributesOfItem(atPath: file.url.path),
                  let actualSize = attributes[.size] as? NSNumber,
                  actualSize.int64Value == file.entry.size,
                  let data = try? Data(contentsOf: file.url),
                  Int64(data.count) == file.entry.size else {
                return nil
            }
            total += Int64(data.count)
            guard total <= exportCap else { return nil }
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
                "mimeType": file.entry.mimeType,
                "summary": file.entry.summary,
                "sourceAccountName": sanitizedSourceAccountName(file.entry.sourceAccountName),
                "createdAt": ISO8601DateFormatter().string(from: file.entry.createdAt),
                "file": path
            ])
        }
        guard zipEntries.count == job.files.count else { return nil }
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
            return nil
        }
        zipEntries.insert((path: "manifest.json", data: manifestData), at: 0)
        guard let zipData = ZipArchive.makeStoredZip(entries: zipEntries) else {
            return nil
        }
        return stageDataForManualPick(
            data: zipData,
            displayName: "\(sanitizedFileName(space.name)).musespace.zip",
            in: job.manualPickDirectory
        )
    }

    /// A parsed .musespace.zip waiting for the user to choose the new
    /// binding (import always re-locks binding per this selection and
    /// remaps every entry ID).
    struct PendingSpaceImport {
        var suggestedName: String
        var colorHex: String
        var files: [(displayName: String, data: Data, summary: String, sourceAccountName: String?)]
    }

    enum SpaceImportError: Error, Equatable {
        case invalidArchive
        case tooLarge
        case missingFiles
        case saveFailed
    }

    /// Parses and validates an archive without committing anything.
    /// Safety limits: entries ≤500, single ≤256MB, file total
    /// ≤512MB plus a manifest ≤8MB counted separately (both
    /// enforced inside `ZipArchive.read` before/during extraction
    /// via a 512MB+8MB extracted cap, so a zip bomb never
    /// materializes; the split below then rejects file bytes
    /// over 512MB). Counting the manifest inside the 512MB made
    /// a full-size own export un-re-importable. Zip-slip
    /// rejected, referenced files must all be present, no two
    /// manifest entries may resolve to the same archive file,
    /// and a declared manifest size must match the actual bytes.
    nonisolated static func parseSpaceArchive(data: Data) -> Result<PendingSpaceImport, SpaceImportError> {
        let archive: [ZipArchive.Entry]
        var limits = ZipArchive.ReadLimits()
        limits.maxTotalSize = 512 * 1024 * 1024 + 8 * 1024 * 1024
        switch ZipArchive.read(data: data, limits: limits) {
        case .success(let entries):
            archive = entries
        case .failure(.tooLarge):
            return .failure(.tooLarge)
        case .failure(.invalid):
            return .failure(.invalidArchive)
        }
        guard archive.count <= 501 else { return .failure(.tooLarge) }
        guard let manifestEntry = archive.first(where: {
            ($0.path as NSString).lastPathComponent == "manifest.json"
        }), manifestEntry.data.count <= 8 * 1024 * 1024,
              let root = try? JSONSerialization.jsonObject(with: manifestEntry.data) as? [String: Any]
        else {
            return .failure(.invalidArchive)
        }
        var total: Int64 = 0
        for entry in archive {
            if entry.path.contains("..") || entry.path.hasPrefix("/") {
                return .failure(.invalidArchive)
            }
            if Int64(entry.data.count) > maxFileSize {
                return .failure(.tooLarge)
            }
            // Only the manifest itself is exempt from the file
            // total (capped at 8MB above); every other entry,
            // referenced or not, counts against 512MB.
            if entry.path != manifestEntry.path {
                total += Int64(entry.data.count)
                if total > 512 * 1024 * 1024 {
                    return .failure(.tooLarge)
                }
            }
        }
        let spaceObject = root["space"] as? [String: Any]
        let suggestedName = (spaceObject?["name"] as? String)
            ?? (root["name"] as? String)
            ?? "Shared Space"
        let colorHex = (spaceObject?["colorHex"] as? String) ?? AccountPalette.colors[4]
        let rawEntries = (root["entries"] as? [[String: Any]])
            ?? (root["items"] as? [[String: Any]])
            ?? (root["files"] as? [[String: Any]])
            ?? []
        guard rawEntries.count <= maxEntriesPerSpace else { return .failure(.tooLarge) }

        // Archive paths are already unique (ZipArchive rejects
        // duplicates), so this map cannot silently pick a winner.
        let byPath = Dictionary(
            archive.map { ($0.path, $0.data) },
            uniquingKeysWith: { first, _ in first }
        )
        var files: [(displayName: String, data: Data, summary: String, sourceAccountName: String?)] = []
        var resolvedPaths: Set<String> = []
        for raw in rawEntries {
            let name = (raw["name"] as? String) ?? (raw["title"] as? String) ?? ""
            let filePath = (raw["file"] as? String) ?? (raw["path"] as? String) ?? ""
            guard !name.isEmpty, !filePath.isEmpty,
                  !filePath.contains(".."), !filePath.hasPrefix("/") else {
                return .failure(.invalidArchive)
            }
            // Exact path first. The bare-name fallback (legacy
            // manifests that record just the file name) applies
            // only to bare names — never substitute a same-named
            // file from another directory for a missing path.
            let resolvedPath: String
            if byPath[filePath] != nil {
                resolvedPath = filePath
            } else if (filePath as NSString).lastPathComponent == filePath,
                      byPath["files/\(filePath)"] != nil {
                resolvedPath = "files/\(filePath)"
            } else {
                return .failure(.missingFiles)
            }
            // Two manifest entries resolving to one archive file
            // means one entry's real bytes are missing and the
            // other's would be duplicated under both names.
            guard resolvedPaths.insert(resolvedPath.lowercased()).inserted,
                  let fileData = byPath[resolvedPath] else {
                return .failure(.invalidArchive)
            }
            if let declaredSize = raw["size"] as? NSNumber,
               declaredSize.int64Value != Int64(fileData.count) {
                return .failure(.invalidArchive)
            }
            files.append((
                displayName: sanitizedFileName(name),
                data: fileData,
                summary: String(((raw["summary"] as? String) ?? "").prefix(500)),
                sourceAccountName: {
                    let sanitized = sanitizedSourceAccountName(
                        raw["sourceAccountName"] as? String
                    )
                    return sanitized.isEmpty ? nil : sanitized
                }()
            ))
        }
        return .success(PendingSpaceImport(
            suggestedName: String(suggestedName.prefix(32)),
            colorHex: colorHex,
            files: files
        ))
    }

    /// Commits a parsed import as a brand-new space with the binding
    /// the user just selected. Rolls back completely on failure.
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
        for file in pending.files {
            let temp = fileManager.temporaryDirectory
                .appendingPathComponent("shared-import-\(UUID().uuidString)")
            do {
                try file.data.write(to: temp, options: [.atomic])
            } catch {
                deleteSpace(id: space.id)
                return .failure(.saveFailed)
            }
            let result = await importOneFile(
                spaceID: space.id,
                sourceURL: temp,
                displayName: file.displayName,
                sourceAccount: nil,
                sourceAccountNameOverride: file.sourceAccountName
            )
            try? fileManager.removeItem(at: temp)
            if case .failure = result {
                deleteSpace(id: space.id)
                return .failure(.saveFailed)
            }
        }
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
        name = name.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map { Character($0) }
            .reduce(into: "") { $0.append($1) }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        if name.isEmpty { name = "file" }
        if name.count > 120 {
            let ext = (name as NSString).pathExtension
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
