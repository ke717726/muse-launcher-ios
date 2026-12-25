import Compression
import Foundation

/// Minimal ZIP support with no third-party dependency, just enough for
/// .musespace.zip bundles and multi-file feed packages.
///
/// Writing uses the stored (uncompressed) method, which every unzip
/// tool reads. Reading accepts stored and deflate entries (the method
/// desktop/Android tools produce), inflating through Apple's
/// Compression framework.
///
/// Reading is bounded *before and during* extraction, never after:
/// the central directory is fully validated first (entry count,
/// per-entry and total declared sizes, duplicate paths, data ranges,
/// overlapping local headers/data/descriptors), so a few-MB zip bomb
/// is rejected from its headers without inflating anything. Entries
/// are then streamed chunk-by-chunk straight to staging files (never
/// materialized whole in memory: a single entry may be 256MB) with a
/// hard output cap per entry enforced *while* inflating, so a header
/// that understates the real size aborts mid-stream. On any failure
/// every partially extracted file is deleted.
enum ZipArchive {
    /// One extracted entry: bytes live in the staging file at `url`,
    /// never in memory.
    struct ExtractedEntry: Sendable {
        var path: String
        var url: URL
        var size: Int
    }

    /// Header-only view of one entry, from `inspect`.
    struct EntryInfo: Sendable {
        var path: String
        var uncompressedSize: Int
    }

    /// Hard caps for `read`. Defaults match the .musespace import
    /// limits: at most 500 files plus a manifest, a single file no
    /// larger than the per-file storage cap, and a total extracted
    /// size no larger than the export cap. The space importer
    /// raises maxTotalSize by the 8MB manifest allowance and then
    /// splits manifest vs file bytes itself, so a full-size own
    /// export (512MB of files plus its manifest) re-imports and
    /// nothing bigger is ever held.
    struct ReadLimits: Sendable {
        var maxEntries: Int = 501
        var maxEntrySize: Int = 256 * 1024 * 1024
        var maxTotalSize: Int = 512 * 1024 * 1024
        var maxInputSize: Int = ZipArchive.maxInputSize
    }

    /// Largest archive file worth loading at all (a stored export at
    /// the total cap plus header overhead). Callers should check the
    /// file size against this before reading it into memory.
    static let maxInputSize: Int = 560 * 1024 * 1024

    enum ReadError: Error, Equatable, Sendable {
        case cancelled
        case invalid
        case tooLarge
        /// A staging file could not be created/written (disk full,
        /// permissions): the archive itself may be fine.
        case ioFailed
    }

    /// Reads a picked import file with a hard size cap, checking the
    /// file size *before* loading and then streaming at most
    /// `limit + 1` bytes, so an oversized (or size-unknown, e.g.
    /// cloud-placeholder) file is rejected without ever being held
    /// whole in memory. Returns nil when unreadable or over the cap.
    static func readBounded(url: URL, limit: Int) -> Data? {
        // limit + 1 below must never overflow.
        guard limit >= 0, limit < Int.max else { return nil }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > limit {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        var data = Data()
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > 0 {
            data.reserveCapacity(min(size, limit))
        }
        while data.count <= limit {
            if Task.isCancelled { return nil }
            let chunk: Data?
            do {
                chunk = try handle.read(
                    upToCount: min(1 << 20, limit + 1 - data.count)
                )
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            data.append(chunk)
        }
        return data.count <= limit ? data : nil
    }

    // MARK: Reading (stored + deflate)

    /// One central-directory record after validation, before any of
    /// its bytes are extracted.
    private struct Record {
        var path: String
        var method: UInt16
        var dataRange: Range<Int>
        var uncompressedSize: Int
        var crc: UInt32
        /// Effective per-entry cap: the stricter of the global entry
        /// cap and any caller-supplied limit for this path (e.g. the
        /// 8MB manifest cap), enforced from the declared size in
        /// pass 1 and again on produced bytes while inflating.
        var sizeLimit: Int
    }

    /// Header-only validation: parses and validates the whole
    /// central directory (every limit, path, range and overlap)
    /// without extracting a byte, so callers can pick out special
    /// entries (the manifest), check declared sizes against disk
    /// space, and only then extract. `.tooLarge` when a count/size
    /// cap is exceeded, `.invalid` on any structural problem.
    static func inspect(
        data: Data,
        limits: ReadLimits = ReadLimits()
    ) -> Result<[EntryInfo], ReadError> {
        parseRecords(data: data, limits: limits, entrySizeLimit: nil)
            .map { records in
                records.map {
                    EntryInfo(path: $0.path, uncompressedSize: $0.uncompressedSize)
                }
            }
    }

    /// Validates the central directory, then streams every entry to
    /// a staging file (`spill-<index>`) inside `directory`, in
    /// fixed-size chunks: peak memory is one chunk regardless of
    /// entry size, and the per-entry cap (global, or the caller's
    /// stricter `entrySizeLimit` for a path) aborts inflation the
    /// moment produced bytes would exceed it. CRC-32 is verified
    /// incrementally over the streamed bytes. Any failure deletes
    /// every file this call created; a partial extraction is never
    /// returned. `directory` must already exist.
    static func extract(
        data: Data,
        limits: ReadLimits = ReadLimits(),
        to directory: URL,
        entrySizeLimit: ((String) -> Int)? = nil
    ) -> Result<[ExtractedEntry], ReadError> {
        let records: [Record]
        switch parseRecords(
            data: data, limits: limits, entrySizeLimit: entrySizeLimit
        ) {
        case .success(let parsed): records = parsed
        case .failure(let error): return .failure(error)
        }
        let fm = FileManager.default
        var extracted: [ExtractedEntry] = []
        extracted.reserveCapacity(records.count)
        func discardAll() {
            for entry in extracted {
                try? fm.removeItem(at: entry.url)
            }
        }
        var extractedTotal = 0
        for (index, record) in records.enumerated() {
            if Task.isCancelled {
                discardAll()
                return .failure(.cancelled)
            }
            guard record.uncompressedSize <= limits.maxTotalSize - extractedTotal else {
                discardAll()
                return .failure(.tooLarge)
            }
            let destination = directory
                .appendingPathComponent("spill-\(index)")
            // Never write through a pre-planted symlink at the
            // staging name: remove whatever is there first.
            if fm.fileExists(atPath: destination.path)
                || (try? fm.destinationOfSymbolicLink(
                    atPath: destination.path
                )) != nil {
                try? fm.removeItem(at: destination)
            }
            // Removal is best-effort above; if anything (in
            // particular a symlink, dangling or not) is still
            // at the staging name, createFile would follow it
            // and truncate its target. Fail instead.
            guard !fm.fileExists(atPath: destination.path),
                  (try? fm.destinationOfSymbolicLink(
                      atPath: destination.path
                  )) == nil else {
                discardAll()
                return .failure(.ioFailed)
            }
            guard fm.createFile(atPath: destination.path, contents: nil),
                  let writer = try? FileHandle(forWritingTo: destination) else {
                discardAll()
                return .failure(.ioFailed)
            }
            let compressed = data[
                (data.startIndex + record.dataRange.lowerBound)
                    ..< (data.startIndex + record.dataRange.upperBound)
            ]
            let outcome: (size: Int, crc: UInt32)?
            var writeFailed = false
            switch record.method {
            case 0:
                outcome = copyStored(
                    compressed, to: writer, limit: record.sizeLimit,
                    writeFailed: &writeFailed
                )
            case 8:
                outcome = inflate(
                    compressed, to: writer,
                    expectedSize: record.uncompressedSize,
                    limit: record.sizeLimit,
                    writeFailed: &writeFailed
                )
            default:
                outcome = nil
            }
            try? writer.close()
            // CRC-32 from the central directory must match the
            // streamed bytes: a corrupted or substituted entry
            // (bit rot, tampered archive, inflate fallback picking
            // the wrong stream) is rejected whole instead of
            // being imported as if intact.
            guard let outcome, outcome.size == record.uncompressedSize,
                  outcome.crc == record.crc else {
                try? fm.removeItem(at: destination)
                discardAll()
                if Task.isCancelled {
                    return .failure(.cancelled)
                }
                return .failure(writeFailed ? .ioFailed : .invalid)
            }
            extractedTotal += outcome.size
            extracted.append(ExtractedEntry(
                path: record.path, url: destination, size: outcome.size
            ))
        }
        return .success(extracted)
    }

    /// Streams a stored entry to `writer` in 1MB slices of the
    /// (typically memory-mapped) archive buffer, CRC-ing as it goes.
    private static func copyStored(
        _ data: Data,
        to writer: FileHandle,
        limit: Int,
        writeFailed: inout Bool
    ) -> (size: Int, crc: UInt32)? {
        guard data.count <= limit else { return nil }
        var crc: UInt32 = 0xFFFF_FFFF
        var offset = 0
        while offset < data.count {
            if Task.isCancelled { return nil }
            let end = min(offset + (1 << 20), data.count)
            let slice = data[
                (data.startIndex + offset)..<(data.startIndex + end)
            ]
            crc = crc32Update(crc, slice)
            do {
                try writer.write(contentsOf: slice)
            } catch {
                writeFailed = true
                return nil
            }
            offset = end
        }
        return (data.count, crc ^ 0xFFFF_FFFF)
    }

    /// Pass 1 shared by `inspect`/`extract`: validate the whole
    /// central directory and every limit before extracting a single
    /// byte. A zip bomb is rejected here, from its declared sizes
    /// alone.
    private static func parseRecords(
        data: Data,
        limits: ReadLimits,
        entrySizeLimit: ((String) -> Int)?
    ) -> Result<[Record], ReadError> {
        guard limits.maxEntries >= 0, limits.maxEntrySize >= 0,
              limits.maxTotalSize >= 0, limits.maxInputSize >= 0 else {
            return .failure(.invalid)
        }
        guard data.count >= 22 else { return .failure(.invalid) }
        guard data.count <= limits.maxInputSize else {
            return .failure(.tooLarge)
        }

        // Locate the end-of-central-directory record (scan the tail,
        // allowing a trailing comment of up to 64KB).
        var eocdOffset: Int?
        var entryCount: UInt16 = 0
        var centralSize: UInt32 = 0
        var centralOffset: UInt32 = 0
        let tailStart = max(0, data.count - 22 - 65536)
        var cursor = data.count - 22
        while cursor >= tailStart {
            if cursor % 4096 == 0, Task.isCancelled {
                return .failure(.cancelled)
            }
            // A signature inside the archive comment (or entry
            // data) is not the EOCD: only accept a record whose
            // comment length lands exactly on EOF, whose disk
            // fields describe a single-disk archive, and whose
            // central directory ends exactly where it begins.
            // Anything else keeps the scan going instead of
            // trusting attacker-chosen offsets/counts.
            if readUInt32(data, cursor) == 0x0605_4B50,
               let diskNumber = readUInt16(data, cursor + 4),
               let centralDisk = readUInt16(data, cursor + 6),
               let countOnDisk = readUInt16(data, cursor + 8),
               let count = readUInt16(data, cursor + 10),
               let size = readUInt32(data, cursor + 12),
               let offset = readUInt32(data, cursor + 16),
               let commentLength = readUInt16(data, cursor + 20),
               diskNumber == 0, centralDisk == 0,
               countOnDisk == count,
               cursor + 22 + Int(commentLength) == data.count,
               Int(offset) + Int(size) == cursor {
                eocdOffset = cursor
                entryCount = count
                centralSize = size
                centralOffset = offset
                break
            }
            cursor -= 1
        }
        guard eocdOffset != nil else {
            return .failure(.invalid)
        }
        // Absolute sanity bound on central records (extractable files
        // get the stricter limits.maxEntries below; the slack covers
        // directory and __MACOSX records that are skipped).
        // Overflow-safe form: a caller passing maxEntries near
        // Int.max must not trap on the +512 slack.
        guard Int(entryCount) - 512 <= limits.maxEntries else {
            return .failure(.tooLarge)
        }

        var records: [Record] = []
        var seenPaths: Set<String> = []
        var declaredTotal = 0
        // Byte ranges claimed by each entry's local header + data +
        // optional data descriptor. Two entries claiming the same
        // bytes (one entry's data doubling as another's header, a
        // descriptor aliasing the next header, ...) means the bytes
        // extracted are not the bytes the directory described.
        var claimedRanges: [Range<Int>] = []
        var offset = Int(centralOffset)
        for _ in 0..<Int(entryCount) {
            if Task.isCancelled { return .failure(.cancelled) }
            guard offset + 46 <= data.count,
                  readUInt32(data, offset) == 0x0201_4B50,
                  let flags = readUInt16(data, offset + 8),
                  let method = readUInt16(data, offset + 10),
                  let crc = readUInt32(data, offset + 16),
                  let compressedSize = readUInt32(data, offset + 20),
                  let uncompressedSize = readUInt32(data, offset + 24),
                  let nameLength = readUInt16(data, offset + 28),
                  let extraLength = readUInt16(data, offset + 30),
                  let commentLength = readUInt16(data, offset + 32),
                  let localOffset = readUInt32(data, offset + 42) else {
                return .failure(.invalid)
            }
            let nameStart = offset + 46
            let nameEnd = nameStart + Int(nameLength)
            guard nameEnd + Int(extraLength) + Int(commentLength) <= data.count else {
                return .failure(.invalid)
            }
            let nameData = data.subdata(
                in: (data.startIndex + nameStart)..<(data.startIndex + nameEnd)
            )
            guard let name = String(data: nameData, encoding: .utf8) else {
                return .failure(.invalid)
            }
            offset = nameEnd + Int(extraLength) + Int(commentLength)

            // Skip directories and metadata noise; they are never
            // extracted, so they do not count against the caps.
            // Their names are still path-checked (minus the
            // trailing slash): a "__MACOSX/../../evil" or absolute
            // directory record means the archive is not what it
            // claims, and no later consumer should have to wonder
            // whether a skipped name was safe.
            if name.isEmpty || name.hasSuffix("/") || name.hasPrefix("__MACOSX/") {
                let trimmed = name.hasSuffix("/")
                    ? String(name.dropLast()) : name
                // Traversal/absolute/backslash/control only --
                // not the full extracted-entry rules (trailing
                // dot/space, component length), which legitimate
                // directory records can trip.
                let components = trimmed.split(
                    separator: "/", omittingEmptySubsequences: false
                )
                guard !trimmed.hasPrefix("/"), !trimmed.contains("\\"),
                      !trimmed.unicodeScalars.contains(where: {
                          CharacterSet.controlCharacters.contains($0)
                      }),
                      components.allSatisfy({
                          !$0.isEmpty && $0 != ".." && $0 != "."
                      }) || trimmed.isEmpty else {
                    return .failure(.invalid)
                }
                continue
            }
            guard records.count < limits.maxEntries else {
                return .failure(.tooLarge)
            }
            // Only the UTF-8-name (0x0800) and data-descriptor
            // (0x0008) flag bits are understood. Encrypted entries
            // (0x0001), patched/strong-encryption/masked local
            // headers and every other flag change how the bytes
            // must be interpreted; extracting them as plain
            // stored/deflate data would silently produce garbage
            // or attacker-chosen content.
            guard flags & ~UInt16(0x0808) == 0 else {
                return .failure(.invalid)
            }
            // Path safety for every consumer, not just the space
            // importer: no absolute paths, drive prefixes,
            // backslash separators, parent/current/empty components
            // or control characters (zip-slip on any later
            // unzip/write, and `files/./x` aliasing `files/x` past
            // the duplicate check).
            guard isSafeEntryPath(name) else {
                return .failure(.invalid)
            }
            // Same path twice (case- and normalization-insensitively,
            // matching the filesystems these archives land on) would
            // let one entry's bytes silently stand in for another's.
            guard seenPaths.insert(pathKey(name)).inserted else {
                return .failure(.invalid)
            }
            guard method == 0 || method == 8 else {
                return .failure(.invalid)
            }
            // ZIP64 sentinel sizes/offsets are unsupported: the real
            // values hide in extra fields this reader does not
            // parse, so the declared caps below could not be
            // trusted. (Entry caps reject them as tooLarge anyway;
            // the local offset needs its own check.)
            guard localOffset != 0xFFFF_FFFF else {
                return .failure(.invalid)
            }
            let sizeLimit = min(
                limits.maxEntrySize, entrySizeLimit?(name) ?? Int.max
            )
            guard Int(uncompressedSize) <= sizeLimit else {
                return .failure(.tooLarge)
            }
            guard Int(uncompressedSize) <= limits.maxTotalSize - declaredTotal else {
                return .failure(.tooLarge)
            }
            declaredTotal += Int(uncompressedSize)
            if method == 0 {
                guard compressedSize == uncompressedSize else {
                    return .failure(.invalid)
                }
            }

            // Resolve the data range through the local header (its
            // name/extra lengths may differ from the central record).
            let local = Int(localOffset)
            guard local + 30 <= Int(centralOffset),
                  readUInt32(data, local) == 0x0403_4B50,
                  let localFlags = readUInt16(data, local + 6),
                  let localMethod = readUInt16(data, local + 8),
                  let localCRC = readUInt32(data, local + 14),
                  let localCompressed = readUInt32(data, local + 18),
                  let localUncompressed = readUInt32(data, local + 22),
                  let localNameLength = readUInt16(data, local + 26),
                  let localExtraLength = readUInt16(data, local + 28) else {
                return .failure(.invalid)
            }
            // The local header must describe the same entry as the
            // central record: a mismatch means the bytes at this
            // offset are not the entry the directory validated
            // (name/method/flags/size substitution). With a data
            // descriptor the local CRC/sizes may be zero and are
            // filled in after the data; otherwise they must match
            // exactly.
            let localNameStart = local + 30
            let localNameEnd = localNameStart + Int(localNameLength)
            guard localFlags == flags, localMethod == method,
                  localNameEnd <= data.count,
                  data.subdata(
                      in: (data.startIndex + localNameStart)
                          ..< (data.startIndex + localNameEnd)
                  ) == nameData,
                  flags & 0x0008 != 0
                      || (localCRC == crc
                          && localCompressed == compressedSize
                          && localUncompressed == uncompressedSize) else {
                return .failure(.invalid)
            }
            let dataStart = local + 30 + Int(localNameLength) + Int(localExtraLength)
            let dataEnd = dataStart + Int(compressedSize)
            // Entry data must live before the central directory,
            // never overlap it (or the EOCD).
            guard dataStart >= local, dataStart <= dataEnd,
                  dataEnd <= Int(centralOffset) else {
                return .failure(.invalid)
            }
            // With a data descriptor, the CRC/sizes repeat after the
            // data (optionally behind the descriptor signature).
            // They must agree with the central record, and the
            // descriptor bytes belong to this entry's claimed range
            // so they cannot alias the next entry's header.
            var claimedEnd = dataEnd
            if flags & 0x0008 != 0 {
                let hasSignature = readUInt32(data, dataEnd) == 0x0807_4B50
                let descriptorStart = dataEnd + (hasSignature ? 4 : 0)
                guard descriptorStart + 12 <= Int(centralOffset),
                      readUInt32(data, descriptorStart) == crc,
                      readUInt32(data, descriptorStart + 4) == compressedSize,
                      readUInt32(data, descriptorStart + 8) == uncompressedSize else {
                    return .failure(.invalid)
                }
                claimedEnd = descriptorStart + 12
            }
            claimedRanges.append(local..<claimedEnd)
            records.append(Record(
                path: name,
                method: method,
                dataRange: dataStart..<dataEnd,
                uncompressedSize: Int(uncompressedSize),
                crc: crc,
                sizeLimit: sizeLimit
            ))
        }

        // The records must consume the central directory exactly:
        // trailing unparsed records would be entries the limits
        // above never saw.
        guard offset == Int(centralOffset) + Int(centralSize) else {
            return .failure(.invalid)
        }
        // No two entries may claim overlapping bytes. Unclaimed
        // gaps (alignment padding, prepended stubs) are tolerated;
        // shared bytes are not.
        let sortedRanges = claimedRanges.sorted { $0.lowerBound < $1.lowerBound }
        for (previous, next) in zip(sortedRanges, sortedRanges.dropFirst())
        where next.lowerBound < previous.upperBound {
            return .failure(.invalid)
        }
        return .success(records)
    }

    /// Path safety shared by writer and reader: no absolute or
    /// drive paths, backslashes, control characters, or
    /// empty/current/parent components.
    private static func isSafeEntryPath(_ name: String) -> Bool {
        let components = name.split(
            separator: "/", omittingEmptySubsequences: false
        )
        return !name.isEmpty && name.utf8.count <= 512
            && !name.hasPrefix("/")
            && !name.hasSuffix("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            })
            && components.allSatisfy { component in
                // Per-component filesystem limit, plus the
                // trailing dot/space spellings some filesystems
                // fold onto the bare name (aliasing past the
                // duplicate check).
                !component.isEmpty && component != ".."
                    && component != "."
                    && component.utf8.count <= 255
                    && !component.hasSuffix(".")
                    && !component.hasSuffix(" ")
            }
            && !(name.count >= 2
                && name[name.index(name.startIndex, offsetBy: 1)] == ":")
    }

    /// Duplicate-detection key for archive paths: case-folded and
    /// canonically composed, matching how APFS treats names.
    private static func pathKey(_ path: String) -> String {
        path.lowercased().precomposedStringWithCanonicalMapping
    }

    /// Raw DEFLATE inflate via the Compression framework, streamed
    /// chunk-by-chunk into `writer`. Apple's COMPRESSION_ZLIB
    /// consumes a raw deflate stream; if a producer wrapped it in a
    /// zlib header instead, retry past the header (truncating the
    /// partial output first). Returns bytes produced + CRC, or nil
    /// on any structural failure; `writeFailed` distinguishes a
    /// staging write error (disk full) from a corrupt stream.
    private static func inflate(
        _ data: Data,
        to writer: FileHandle,
        expectedSize: Int,
        limit: Int,
        writeFailed: inout Bool
    ) -> (size: Int, crc: UInt32)? {
        if let raw = inflateRaw(
            data, to: writer, expectedSize: expectedSize,
            limit: limit, allowedTrailing: 0,
            writeFailed: &writeFailed
        ) {
            return raw
        }
        if writeFailed || Task.isCancelled { return nil }
        if data.count > 6 {
            do {
                try writer.truncate(atOffset: 0)
                try writer.seek(toOffset: 0)
            } catch {
                writeFailed = true
                return nil
            }
            // Zlib wrapper: 2-byte header dropped above, the
            // 4-byte Adler-32 trailer remains after the raw
            // deflate stream and is the only trailing data
            // allowed (content is CRC-verified by the caller).
            return inflateRaw(
                data.dropFirst(2), to: writer,
                expectedSize: expectedSize, limit: limit,
                allowedTrailing: 4,
                writeFailed: &writeFailed
            )
        }
        return nil
    }

    /// Streaming inflate with a hard output cap: output is produced
    /// in fixed-size chunks, written straight to the staging file,
    /// and the stream is aborted the moment it would exceed
    /// `limit`/`expectedSize`, so a header that understates the
    /// real decompressed size can never force a larger write (or
    /// allocation) than the cap allows.
    private static func inflateRaw(
        _ data: Data,
        to writer: FileHandle,
        expectedSize: Int,
        limit: Int,
        allowedTrailing: Int,
        writeFailed: inout Bool
    ) -> (size: Int, crc: UInt32)? {
        guard !data.isEmpty, expectedSize <= limit else { return nil }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(
            &stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB
        ) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        var producedTotal = 0
        var crc: UInt32 = 0xFFFF_FFFF
        let chunkSize = 256 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var succeeded = false
        data.withUnsafeBytes { (srcBuffer: UnsafeRawBufferPointer) in
            guard let srcBase = srcBuffer.baseAddress?
                .assumingMemoryBound(to: UInt8.self) else {
                return
            }
            stream.src_ptr = srcBase
            stream.src_size = data.count
            while true {
                // Poll per output chunk: a 256MB inflate must
                // stop when the importing page goes away, not
                // run to completion unseen.
                if Task.isCancelled { return }
                var produced = 0
                var status = COMPRESSION_STATUS_ERROR
                chunk.withUnsafeMutableBufferPointer { dstBuffer in
                    stream.dst_ptr = dstBuffer.baseAddress!
                    stream.dst_size = chunkSize
                    // Flag 1 = COMPRESSION_STREAM_FINALIZE: all input
                    // is already provided, so the stream must end
                    // within it.
                    status = compression_stream_process(&stream, 1)
                    produced = chunkSize - stream.dst_size
                }
                if produced > 0 {
                    guard producedTotal + produced <= limit,
                          producedTotal + produced <= expectedSize else {
                        return
                    }
                    let slice = chunk[..<produced]
                    crc = slice.withUnsafeBufferPointer { buffer in
                        crc32Update(crc, UnsafeRawBufferPointer(buffer))
                    }
                    do {
                        try writer.write(contentsOf: Data(slice))
                    } catch {
                        writeFailed = true
                        return
                    }
                    producedTotal += produced
                }
                if status == COMPRESSION_STATUS_END {
                    // Trailing bytes past the deflate stream
                    // mean the compressed range holds more
                    // than this entry; reject instead of
                    // ignoring the surplus.
                    succeeded = producedTotal == expectedSize
                        && stream.src_size == allowedTrailing
                    return
                }
                // Error, or no progress with input exhausted
                // (truncated stream): abort.
                guard status == COMPRESSION_STATUS_OK, produced > 0 else {
                    return
                }
            }
        }
        return succeeded ? (producedTotal, crc ^ 0xFFFF_FFFF) : nil
    }

    // MARK: CRC-32 (IEEE), slicing-by-8

    /// Eight tables for slicing-by-8: table 0 is the classic
    /// byte table, table k advances the CRC by k extra zero bytes.
    /// The old per-byte `for byte in data` loop over a 256MB entry
    /// (Data's byte iterator, one table lookup per byte) was a
    /// measurable slice of import/export time; this processes
    /// eight bytes per step over the raw buffer.
    private static let crcTables: [[UInt32]] = {
        var tables: [[UInt32]] = [
            (0..<256).map { value in
                var crc = UInt32(value)
                for _ in 0..<8 {
                    crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
                }
                return crc
            }
        ]
        for level in 1..<8 {
            let previous = tables[level - 1]
            tables.append(previous.map {
                ($0 >> 8) ^ tables[0][Int($0 & 0xFF)]
            })
        }
        return tables
    }()

    /// Incremental CRC-32 (pre-final-xor state in and out), shared
    /// with the streamed export writer in SharedSpace so both use
    /// the same batched implementation.
    static func crc32Update(_ crc: UInt32, _ data: Data) -> UInt32 {
        data.withUnsafeBytes { crc32Update(crc, $0) }
    }

    static func crc32Update(
        _ crc: UInt32,
        _ buffer: UnsafeRawBufferPointer
    ) -> UInt32 {
        guard let base = buffer.baseAddress, !buffer.isEmpty else {
            return crc
        }
        let tables = crcTables
        var crc = crc
        var index = 0
        let count = buffer.count
        while index + 8 <= count {
            // Little-endian assembly (no alignment assumption).
            let word = UInt32(base.load(fromByteOffset: index, as: UInt8.self))
                | (UInt32(base.load(fromByteOffset: index + 1, as: UInt8.self)) << 8)
                | (UInt32(base.load(fromByteOffset: index + 2, as: UInt8.self)) << 16)
                | (UInt32(base.load(fromByteOffset: index + 3, as: UInt8.self)) << 24)
            let mixed = crc ^ word
            crc = tables[7][Int(mixed & 0xFF)]
                ^ tables[6][Int((mixed >> 8) & 0xFF)]
                ^ tables[5][Int((mixed >> 16) & 0xFF)]
                ^ tables[4][Int(mixed >> 24)]
                ^ tables[3][Int(base.load(fromByteOffset: index + 4, as: UInt8.self))]
                ^ tables[2][Int(base.load(fromByteOffset: index + 5, as: UInt8.self))]
                ^ tables[1][Int(base.load(fromByteOffset: index + 6, as: UInt8.self))]
                ^ tables[0][Int(base.load(fromByteOffset: index + 7, as: UInt8.self))]
            index += 8
        }
        while index < count {
            let byte = base.load(fromByteOffset: index, as: UInt8.self)
            crc = tables[0][Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
            index += 1
        }
        return crc
    }

    static func crc32(_ data: Data) -> UInt32 {
        crc32Update(0xFFFF_FFFF, data) ^ 0xFFFF_FFFF
    }

    // MARK: Little-endian helpers

    private static func readUInt16(_ data: Data, _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }
}
