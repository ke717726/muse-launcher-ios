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
/// per-entry and total declared sizes, duplicate paths, data ranges),
/// so a few-MB zip bomb is rejected from its headers without
/// inflating anything. Deflate entries are then inflated as a stream
/// in fixed-size chunks with a hard output cap per entry, so a header
/// that understates the real size aborts mid-stream instead of
/// allocating the true (unbounded) size. On any failure the partially
/// extracted result is discarded whole.
enum ZipArchive {
    struct Entry {
        var path: String
        var data: Data
    }

    /// Hard caps for `read`. Defaults match the .musespace import
    /// limits: at most 500 files plus a manifest, a single file no
    /// larger than the per-file storage cap, and a total extracted
    /// size no larger than the export cap. The space importer
    /// raises maxTotalSize by the 8MB manifest allowance and then
    /// splits manifest vs file bytes itself, so a full-size own
    /// export (512MB of files plus its manifest) re-imports and
    /// nothing bigger is ever held.
    struct ReadLimits {
        var maxEntries: Int = 501
        var maxEntrySize: Int = 256 * 1024 * 1024
        var maxTotalSize: Int = 256 * 1024 * 1024
        var maxInputSize: Int = ZipArchive.maxInputSize
    }

    /// Largest archive file worth loading at all (a stored export at
    /// the total cap plus header overhead). Callers should check the
    /// file size against this before reading it into memory.
    static let maxInputSize: Int = 288 * 1024 * 1024

    enum ReadError: Error, Equatable {
        case invalid
        case tooLarge
    }

    /// Reads a picked import file with a hard size cap, checking the
    /// file size *before* loading and then streaming at most
    /// `limit + 1` bytes, so an oversized (or size-unknown, e.g.
    /// cloud-placeholder) file is rejected without ever being held
    /// whole in memory. Returns nil when unreadable or over the cap.
    static func readBounded(url: URL, limit: Int) -> Data? {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > limit {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        var data = Data()
        while data.count <= limit {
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

    // MARK: Writing (stored)

    /// Write-side entry path validation (68 audit P3): the
    /// writer must never emit a path its own importer would
    /// refuse -- absolute, traversal, backslash, drive
    /// prefix, empty/dot components, or control characters.
    static func isValidEntryPath(_ path: String) -> Bool {
        guard !path.isEmpty, path.count <= 512,
              !path.hasPrefix("/"), !path.hasSuffix("/"),
              !path.contains("\\"),
              !path.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              })
        else { return false }
        let parts = path.split(
            separator: "/", omittingEmptySubsequences: false
        )
        guard parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".."
        }) else { return false }
        // Drive prefix, absolute ("C:/...") or drive-relative
        // ("C:...", "C:file"): the reader rejects any entry
        // whose second character is ":", so the writer must
        // refuse the same set or it emits unimportable zips.
        if path.count >= 2,
           path[path.index(path.startIndex, offsetBy: 1)] == ":" {
            return false
        }
        return true
    }

    static func makeStoredZip(entries: [(path: String, data: Data)]) -> Data? {
        guard entries.count <= 1000 else { return nil }
        // Duplicate paths (case-insensitively, matching common unzip
        // filesystems) would make readers silently pick one entry's
        // bytes for both names; refuse to write such an archive.
        var seenPaths: Set<String> = []
        var totalDataSize: Int64 = 0
        for entry in entries {
            guard isValidEntryPath(entry.path),
                  seenPaths.insert(entry.path.lowercased()).inserted else {
                return nil
            }
            totalDataSize += Int64(entry.data.count)
            // Keep every offset comfortably inside UInt32 so the
            // header casts below can never trap.
            guard totalDataSize <= 1024 * 1024 * 1024 else { return nil }
        }
        var out = Data()
        var central = Data()
        // Fixed DOS date/time (2026-01-01) keeps bundles deterministic.
        let dosTime: UInt16 = 0
        let dosDate: UInt16 = UInt16(((2026 - 1980) << 9) | (1 << 5) | 1)

        for entry in entries {
            let nameBytes = [UInt8](entry.path.utf8)
            guard !nameBytes.isEmpty, nameBytes.count <= 512,
                  entry.data.count <= 512 * 1024 * 1024 else {
                return nil
            }
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let localOffset = UInt32(out.count)

            appendUInt32(&out, 0x0403_4B50) // local file header
            appendUInt16(&out, 20)          // version needed
            appendUInt16(&out, 0x0800)      // UTF-8 filename flag
            appendUInt16(&out, 0)           // stored
            appendUInt16(&out, dosTime)
            appendUInt16(&out, dosDate)
            appendUInt32(&out, crc)
            appendUInt32(&out, size)
            appendUInt32(&out, size)
            appendUInt16(&out, UInt16(nameBytes.count))
            appendUInt16(&out, 0)           // extra length
            out.append(contentsOf: nameBytes)
            out.append(entry.data)

            appendUInt32(&central, 0x0201_4B50) // central directory
            appendUInt16(&central, 20)          // version made by
            appendUInt16(&central, 20)          // version needed
            appendUInt16(&central, 0x0800)
            appendUInt16(&central, 0)
            appendUInt16(&central, dosTime)
            appendUInt16(&central, dosDate)
            appendUInt32(&central, crc)
            appendUInt32(&central, size)
            appendUInt32(&central, size)
            appendUInt16(&central, UInt16(nameBytes.count))
            appendUInt16(&central, 0) // extra
            appendUInt16(&central, 0) // comment
            appendUInt16(&central, 0) // disk number
            appendUInt16(&central, 0) // internal attributes
            appendUInt32(&central, 0) // external attributes
            appendUInt32(&central, localOffset)
            central.append(contentsOf: nameBytes)
        }

        let centralOffset = UInt32(out.count)
        out.append(central)
        appendUInt32(&out, 0x0605_4B50) // end of central directory
        appendUInt16(&out, 0)
        appendUInt16(&out, 0)
        appendUInt16(&out, UInt16(entries.count))
        appendUInt16(&out, UInt16(entries.count))
        appendUInt32(&out, UInt32(central.count))
        appendUInt32(&out, centralOffset)
        appendUInt16(&out, 0) // comment length
        return out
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
    }

    /// Parses the central directory, validates every limit from the
    /// headers, and only then extracts. Returns `.tooLarge` when a
    /// count/size cap is exceeded and `.invalid` on any structural
    /// problem; a partial extraction is never returned.
    static func read(
        data: Data,
        limits: ReadLimits = ReadLimits()
    ) -> Result<[Entry], ReadError> {
        let records: [Record]
        switch parseRecords(data: data, limits: limits) {
        case .success(let parsed): records = parsed
        case .failure(let error): return .failure(error)
        }
        var result: [Entry] = []
        result.reserveCapacity(records.count)
        var extractedTotal = 0
        for record in records {
            guard record.uncompressedSize
                    <= limits.maxTotalSize - extractedTotal else {
                return .failure(.tooLarge)
            }
            let compressed = data[
                (data.startIndex + record.dataRange.lowerBound)
                    ..< (data.startIndex + record.dataRange.upperBound)
            ]
            let extracted: Data?
            switch record.method {
            case 0:
                extracted = Data(compressed)
            case 8:
                extracted = inflate(
                    compressed,
                    expectedSize: record.uncompressedSize
                )
            default:
                return .failure(.invalid)
            }
            guard let extracted,
                  extracted.count == record.uncompressedSize,
                  crc32(extracted) == record.crc else {
                return .failure(.invalid)
            }
            extractedTotal += extracted.count
            result.append(Entry(path: record.path, data: extracted))
        }
        return .success(result)
    }

    struct ExtractedEntry {
        var path: String
        var url: URL
        var size: Int64
    }

    /// Streaming extraction: each entry is written to
    /// `directory/<index>` in chunks (stored copies slice the
    /// mapped archive; deflate inflates chunk-by-chunk), with
    /// incremental CRC and the same declared/actual caps as
    /// `read`. Peak memory is one chunk regardless of archive
    /// size, instead of every extracted entry at once. On any
    /// failure the caller discards the whole directory.
    static func extractToDirectory(
        data: Data,
        limits: ReadLimits = ReadLimits(),
        directory: URL
    ) -> Result<[ExtractedEntry], ReadError> {
        let records: [Record]
        switch parseRecords(data: data, limits: limits) {
        case .success(let parsed): records = parsed
        case .failure(let error): return .failure(error)
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
        } catch {
            return .failure(.invalid)
        }
        var result: [ExtractedEntry] = []
        result.reserveCapacity(records.count)
        var extractedTotal = 0
        for (index, record) in records.enumerated() {
            guard record.uncompressedSize
                    <= limits.maxTotalSize - extractedTotal else {
                return .failure(.tooLarge)
            }
            let destination = directory
                .appendingPathComponent("\(index)")
            let compressed = data[
                (data.startIndex + record.dataRange.lowerBound)
                    ..< (data.startIndex + record.dataRange.upperBound)
            ]
            let written: Int?
            switch record.method {
            case 0:
                written = writeStored(
                    compressed, to: destination,
                    expectedSize: record.uncompressedSize,
                    expectedCRC: record.crc
                )
            case 8:
                written = inflateToFile(
                    compressed, to: destination,
                    expectedSize: record.uncompressedSize,
                    expectedCRC: record.crc
                )
            default:
                return .failure(.invalid)
            }
            guard let written,
                  written == record.uncompressedSize else {
                return .failure(.invalid)
            }
            extractedTotal += written
            result.append(ExtractedEntry(
                path: record.path, url: destination,
                size: Int64(written)
            ))
        }
        return .success(result)
    }

    private static func writeStored(
        _ data: Data, to destination: URL,
        expectedSize: Int, expectedCRC: UInt32
    ) -> Int? {
        let fm = FileManager.default
        guard fm.createFile(atPath: destination.path, contents: nil),
              let writer = try? FileHandle(forWritingTo: destination)
        else { return nil }
        defer { try? writer.close() }
        var crc: UInt32 = 0xFFFF_FFFF
        var offset = 0
        while offset < data.count {
            let end = min(offset + 1024 * 1024, data.count)
            let chunk = data[
                (data.startIndex + offset)..<(data.startIndex + end)
            ]
            do { try writer.write(contentsOf: chunk) }
            catch { return nil }
            crc = crc32Update(crc, chunk)
            offset = end
        }
        guard offset == expectedSize,
              (crc ^ 0xFFFF_FFFF) == expectedCRC else { return nil }
        return offset
    }

    private static func parseRecords(
        data: Data,
        limits: ReadLimits
    ) -> Result<[Record], ReadError> {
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
        guard Int(entryCount) <= limits.maxEntries + 512 else {
            return .failure(.tooLarge)
        }

        // Pass 1: validate the whole central directory and every
        // limit before extracting a single byte. A zip bomb is
        // rejected here, from its declared sizes alone.
        var records: [Record] = []
        var seenPaths: Set<String> = []
        var declaredTotal = 0
        var offset = Int(centralOffset)
        for _ in 0..<Int(entryCount) {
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
            guard nameLength <= 512,
                  nameEnd + Int(extraLength) + Int(commentLength) <= data.count else {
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
            if name.isEmpty || name.hasSuffix("/") || name.hasPrefix("__MACOSX/") {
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
            // backslash separators, parent components or control
            // characters (zip-slip on any later unzip/write).
            guard !name.hasPrefix("/"), !name.contains("\\"),
                  !name.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                  }),
                  !name.split(separator: "/").contains(".."),
                  !(name.count >= 2
                      && name[name.index(name.startIndex, offsetBy: 1)] == ":") else {
                return .failure(.invalid)
            }
            // Same path twice (case-insensitively) would let one
            // entry's bytes silently stand in for another's.
            guard seenPaths.insert(name.lowercased()).inserted else {
                return .failure(.invalid)
            }
            guard method == 0 || method == 8 else {
                return .failure(.invalid)
            }
            guard Int(uncompressedSize) <= limits.maxEntrySize else {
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
            guard local + 30 <= data.count,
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
            guard dataStart >= 0, dataStart <= dataEnd,
                  dataEnd <= Int(centralOffset) else {
                return .failure(.invalid)
            }
            records.append(Record(
                path: name,
                method: method,
                dataRange: dataStart..<dataEnd,
                uncompressedSize: Int(uncompressedSize),
                crc: crc
            ))
        }

        // The records must consume the central directory exactly:
        // trailing unparsed records would be entries the limits
        // above never saw.
        guard offset == Int(centralOffset) + Int(centralSize) else {
            return .failure(.invalid)
        }

        return .success(records)
    }

    /// Raw DEFLATE inflate via the Compression framework. Apple's
    /// COMPRESSION_ZLIB consumes a raw deflate stream; if a producer
    /// wrapped it in a zlib header instead, retry past the header.
    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        var output = Data()
        output.reserveCapacity(min(expectedSize, 1024 * 1024))
        let collect: (Data) -> Bool = { chunk in
            output.append(chunk)
            return true
        }
        if inflateRaw(data, expectedSize: expectedSize, sink: collect) {
            return output
        }
        output.removeAll()
        if data.count > 6,
           inflateRaw(
               data.dropFirst(2), expectedSize: expectedSize,
               sink: collect
           ) {
            return output
        }
        return nil
    }

    /// Streaming inflate straight to a file: chunks are written
    /// and CRC'd as produced, never accumulated. A failed raw
    /// attempt truncates the file before the zlib-header retry.
    private static func inflateToFile(
        _ data: Data, to destination: URL,
        expectedSize: Int, expectedCRC: UInt32
    ) -> Int? {
        func attempt(_ input: Data) -> Int? {
            let fm = FileManager.default
            try? fm.removeItem(at: destination)
            guard fm.createFile(
                      atPath: destination.path, contents: nil
                  ),
                  let writer = try? FileHandle(
                      forWritingTo: destination
                  ) else { return nil }
            defer { try? writer.close() }
            var crc: UInt32 = 0xFFFF_FFFF
            var written = 0
            var writeFailed = false
            let ok = inflateRaw(
                input, expectedSize: expectedSize
            ) { chunk in
                do {
                    try writer.write(contentsOf: chunk)
                } catch {
                    writeFailed = true
                    return false
                }
                crc = crc32Update(crc, chunk)
                written += chunk.count
                return true
            }
            guard ok, !writeFailed, written == expectedSize,
                  (crc ^ 0xFFFF_FFFF) == expectedCRC else {
                return nil
            }
            return written
        }
        if let written = attempt(data) { return written }
        if data.count > 6 {
            return attempt(data.dropFirst(2))
        }
        return nil
    }

    /// Streaming inflate with a hard output cap: output is
    /// produced in fixed-size chunks handed to `sink` (false
    /// aborts), and the stream stops the moment it would exceed
    /// `expectedSize`, so a header that understates the real
    /// decompressed size can never force a larger allocation.
    private static func inflateRaw(
        _ data: Data, expectedSize: Int,
        sink: (Data) -> Bool
    ) -> Bool {
        guard !data.isEmpty else { return false }
        let placeholder = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { placeholder.deallocate() }
        var stream = compression_stream(
            dst_ptr: placeholder,
            dst_size: 0,
            src_ptr: placeholder,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(
            &stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB
        ) == COMPRESSION_STATUS_OK else {
            return false
        }
        defer { compression_stream_destroy(&stream) }

        var producedTotal = 0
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
                var produced = 0
                var status = COMPRESSION_STATUS_ERROR
                chunk.withUnsafeMutableBufferPointer { dstBuffer in
                    stream.dst_ptr = dstBuffer.baseAddress ?? placeholder
                    stream.dst_size = chunkSize
                    status = compression_stream_process(&stream, 1)
                    produced = chunkSize - stream.dst_size
                }
                if produced > 0 {
                    guard producedTotal + produced <= expectedSize,
                          sink(Data(chunk[..<produced])) else {
                        return
                    }
                    producedTotal += produced
                }
                if status == COMPRESSION_STATUS_END {
                    succeeded = producedTotal == expectedSize
                    return
                }
                guard status == COMPRESSION_STATUS_OK, produced > 0 else {
                    return
                }
            }
        }
        return succeeded
    }

    // MARK: CRC-32 (IEEE)

    private static let crcTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }

    static func crc32(_ data: Data) -> UInt32 {
        crc32Update(0xFFFF_FFFF, data) ^ 0xFFFF_FFFF
    }

    /// Incremental CRC-32: feed chunks with the running value
    /// (start 0xFFFF_FFFF, xor with 0xFFFF_FFFF at the end).
    static func crc32Update(_ crc: UInt32, _ data: Data) -> UInt32 {
        var crc = crc
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }

    // MARK: Little-endian helpers

    static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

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

/// Housekeeping for `<file>.corrupt-*` archives kept beside a
/// store file when its contents fail to decode. Shared by
/// SharedSpaceStore and WorkflowStore (verbatim copies before).
enum CorruptArchives {
    /// Keep only the newest `keeping` archives beside `url`;
    /// repeated corruption must not accumulate unbounded copies.
    nonisolated static func prune(for url: URL, keeping: Int) {
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        guard let names = try? FileManager.default
            .contentsOfDirectory(atPath: directory.path) else {
            return
        }
        let archives = names
            .filter { $0.hasPrefix(prefix) }
            .sorted(by: >)
        for name in archives.dropFirst(max(0, keeping)) {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(name)
            )
        }
    }
}
