import Foundation
import Darwin
import Compression
import CryptoKit

/// Copies into the backup store with transparent compression (decmpfs, what `ditto
/// --hfsCompression` produces): macOS decompresses on every read, so size, dates and contents
/// look the same to every program. Design and measurements: docs/COMPRESSION.md.
///
/// The source is only read, through a read-only descriptor. The compressed file is built under a
/// temporary name, read back and compared, then renamed: whatever fails before the rename leaves
/// nothing behind, and the caller makes the usual copy.
enum FileCompression {
    /// Logical and occupied size of one compressed copy.
    struct Saved: Equatable {
        var logicalBytes: UInt64
        var plainBytes: UInt64
        var storedBytes: UInt64
    }

    static let chunkSize = 65_536
    /// Smaller files gain a block at most and take longer to compress than to copy (docs/COMPRESSION.md).
    static let minimumSize = 8_193
    /// Chunk offsets are 32 bits: even stored uncompressed, a file of this size fits.
    static let maximumSize = 2 * 1_073_741_824
    static let minimumSaving = 0.10
    /// After this many chunks without the minimum saving the rest of the file is not tried.
    static let trialChunks = 16
    /// Longest attribute macOS accepts for a file whose data fits in it, header included.
    static let maximumInlineSize = 3_802

    static let attributeName = "com.apple.decmpfs"
    static let resourceForkName = "com.apple.ResourceFork"
    private static let headerSize = 16
    private static let inlineLZFSE: UInt32 = 11
    private static let resourceForkLZFSE: UInt32 = 12
    /// A chunk that does not shrink is stored as this byte followed by its data.
    private static let storedMarker: UInt8 = 0xFF
    private static let blockSize: UInt64 = 4_096

    /// Contents that are already compressed: not even tried.
    static let compressedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif", "jxl",
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "mp3", "m4a", "aac", "flac", "ogg", "opus",
        "zip", "gz", "tgz", "xz", "bz2", "zst", "lz4", "br", "7z", "rar", "dmg", "pkg", "xip",
        "jar", "whl", "ipa", "apk", "vsix", "docx", "xlsx", "pptx", "epub", "woff", "woff2",
        "sparsebundle", "pack",
    ]

    /// Whether the volume holding `path` stores decmpfs files (APFS and HFS+ do, ExFAT does not).
    static func isSupported(at path: String) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        struct Reply { var length: UInt32 = 0; var capabilities = vol_capabilities_attr_t() }
        var filesystem = statfs()
        guard statfs(path, &filesystem) == 0 else { return false }
        let mountPoint = withUnsafeBytes(of: &filesystem.f_mntonname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        var reply = Reply()
        guard getattrlist(mountPoint, &request, &reply, MemoryLayout<Reply>.size, 0) == 0 else { return false }
        let bit = UInt32(VOL_CAP_FMT_DECMPFS_COMPRESSION)
        return reply.capabilities.capabilities.0 & reply.capabilities.valid.0 & bit != 0
    }

    /// Copies `source` compressed to `destination`, which must not exist. Nil when the usual copy is
    /// to be made instead (small, already compressed, too little gained, special flags, only in the
    /// cloud, unreadable); throws when something failed or the source changed meanwhile. In both
    /// cases nothing is left at the destination. `afterChunk` lets tests act during the copy.
    static func copy(from source: String, to destination: String,
                     afterChunk: (Int) throws -> Void = { _ in }) throws -> Saved? {
        guard !compressedExtensions.contains((source as NSString).pathExtension.lowercased()) else { return nil }
        // Before opening: most files are tiny, and one only in the cloud must not be touched here.
        // What cannot be read is reported by the usual copy.
        var before = stat()
        guard lstat(source, &before) == 0, isEligible(before) else { return nil }
        let input = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { return nil }
        defer { close(input) }
        guard fstat(input, &before) == 0, isEligible(before),
              fgetxattr(input, resourceForkName, nil, 0, 0, 0) < 0 else { return nil }

        let output = Output(directory: (destination as NSString).deletingLastPathComponent)
        defer { output.discard() }
        guard let digest = try writeCompressed(from: input, size: Int(before.st_size), to: output, afterChunk: afterChunk) else {
            return nil
        }
        guard fchflags(output.file, UInt32(UF_COMPRESSED)) == 0 else { throw posix("chflags") }
        try verify(output.file, digest: digest, size: Int(before.st_size))
        let stored = try copyMetadata(from: input, before, to: output.file)
        // Contents and attributes must belong to the same version of the source.
        var after = stat()
        guard fstat(input, &after) == 0, isUnchanged(before, after) else { throw failure("the file changed while it was copied") }
        try output.publish(as: destination)
        // The ACL last: one that denies deletion would block the rename, or leave the temporary behind.
        // COPYFILE_ACL = 0x01: metadata only, never a clone flag.
        guard fcopyfile(input, output.file, nil, copyfile_flags_t(UInt32(0x01))) == 0 else {
            let error = posix("copy ACL")
            unlink(destination)
            throw error
        }
        return Saved(logicalBytes: UInt64(before.st_size), plainBytes: rounded(UInt64(before.st_size)), storedBytes: stored)
    }

    /// Flags beyond the harmless ones (locked, already compressed, only in the cloud…) are left to
    /// the usual copy, which also keeps the compression of a compressed source.
    private static func isEligible(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_size >= off_t(minimumSize) && info.st_size <= off_t(maximumSize)
            && info.st_flags & ~(keptFlags | UInt32(UF_TRACKED)) == 0
    }

    /// `copyfile` keeps these and drops UF_TRACKED (a document followed by its program).
    private static let keptFlags = UInt32(UF_HIDDEN | UF_NODUMP)

    private static func isUnchanged(_ a: stat, _ b: stat) -> Bool {
        a.st_size == b.st_size && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    /// The compressed file under its temporary name. Created only once the first chunks proved
    /// worth it, so a file left to the usual copy costs no write.
    private final class Output {
        private let path: String
        private(set) var file: Int32 = -1
        private(set) var fork: Int32 = -1
        private var published = false

        init(directory: String) { path = directory + "/.mb4d-" + UUID().uuidString }

        func create() throws {
            file = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw posix("create") }
        }

        func openFork() throws {
            fork = open(path + "/..namedfork/rsrc", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fork >= 0 else { throw posix("open resource fork") }
        }

        func closeFork() {
            if fork >= 0 { close(fork) }
            fork = -1
        }

        func publish(as destination: String) throws {
            guard renamex_np(path, destination, UInt32(RENAME_EXCL)) == 0 else { throw posix("rename") }
            published = true
        }

        func discard() {
            closeFork()
            guard file >= 0 else { return }
            close(file)
            if !published, unlink(path) != 0 { Log.error("Temporary copy not removed: \(path): \(posix("unlink").localizedDescription)") }
        }
    }

    /// Writes the compressed data as extended attributes of `output`. Returns the digest of what
    /// was read, nil when the saving is too small.
    private static func writeCompressed(from input: Int32, size: Int, to output: Output,
                                        afterChunk: (Int) throws -> Void) throws -> SHA256.Digest? {
        let chunks = (size + chunkSize - 1) / chunkSize
        let source = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        // One byte more for the marker of a stored chunk.
        let packed = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize + 1)
        let scratch = UnsafeMutableRawPointer.allocate(
            byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE), alignment: 16)
        defer { source.deallocate(); packed.deallocate(); scratch.deallocate() }

        var digest = SHA256()
        func pack(_ index: Int) throws -> Int {
            let count = min(chunkSize, size - index * chunkSize)
            guard try readFully(input, source, count, at: off_t(index * chunkSize)) == count else {
                throw failure("the file changed while it was copied")
            }
            digest.update(bufferPointer: UnsafeRawBufferPointer(start: source, count: count))
            let length = compression_encode_buffer(packed, count, source, count, scratch, COMPRESSION_LZFSE)
            if length > 0 && length < count { return length }
            packed[0] = storedMarker
            memcpy(packed + 1, source, count)
            return count + 1
        }

        var offsets: [UInt32] = [UInt32((chunks + 1) * 4)]
        offsets.reserveCapacity(chunks + 1)
        var buffer: [UInt8] = []
        var flushed = off_t(offsets[0])
        func flush() throws {
            guard !buffer.isEmpty else { return }
            try writeFully(output.fork, buffer, at: flushed)
            flushed += off_t(buffer.count)
            buffer.removeAll(keepingCapacity: true)
        }
        for index in 0..<chunks {
            let length = try pack(index)
            try afterChunk(index)
            if chunks == 1, headerSize + length <= maximumInlineSize {
                var attribute = header(type: inlineLZFSE, size: size)
                attribute.append(contentsOf: UnsafeBufferPointer(start: packed, count: length))
                try output.create()
                try setAttribute(output.file, attributeName, attribute)
                return digest.finalize()
            }
            buffer.append(contentsOf: UnsafeBufferPointer(start: packed, count: length))
            offsets.append(offsets[index] + UInt32(length))
            if index + 1 == min(trialChunks, chunks) {
                let read = min(size, (index + 1) * chunkSize)
                guard Double(offsets[index + 1]) <= Double(read) * (1 - minimumSaving) else { return nil }
                // A file this short is decided on its whole size, below.
                if chunks > trialChunks { try output.create(); try output.openFork() }
            }
            if output.fork >= 0, buffer.count >= 1_048_576 { try flush() }
        }
        let total = UInt64(offsets[chunks])
        guard Double(rounded(total)) <= Double(rounded(UInt64(size))) * (1 - minimumSaving) else { return nil }
        if output.fork < 0 { try output.create(); try output.openFork() }
        try flush()
        try writeFully(output.fork, offsets.flatMap { bytes($0) }, at: 0)
        output.closeFork()
        try setAttribute(output.file, attributeName, header(type: resourceForkLZFSE, size: size))
        return digest.finalize()
    }

    /// Reads the compressed file back through macOS: it must be what was read from the source.
    private static func verify(_ compressed: Int32, digest: SHA256.Digest, size: Int) throws {
        var info = stat()
        guard fstat(compressed, &info) == 0 else { throw posix("fstat") }
        guard info.st_size == off_t(size), info.st_flags & UInt32(UF_COMPRESSED) != 0 else {
            throw failure("macOS did not accept the compressed copy")
        }
        let length = 1_048_576
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: length)
        defer { buffer.deallocate() }
        var readBack = SHA256()
        var offset = 0
        while offset < size {
            let count = min(length, size - offset)
            guard try readFully(compressed, buffer, count, at: off_t(offset)) == count else {
                throw failure("the compressed copy does not read back whole")
            }
            readBack.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            offset += count
        }
        guard readBack.finalize() == digest else { throw failure("the compressed copy does not read back identical") }
    }

    /// Attributes, owner, mode, flags and the exact dates, as `copyfile` with COPYFILE_ALL
    /// would leave them; dates last. Returns the space the compressed copy takes.
    private static func copyMetadata(from source: Int32, _ info: stat, to output: Int32) throws -> UInt64 {
        // COPYFILE_XATTR = 0x04: metadata only, never a clone flag.
        guard fcopyfile(source, output, nil, copyfile_flags_t(UInt32(0x04))) == 0 else { throw posix("copy attributes") }
        var twin = stat()
        guard fstat(output, &twin) == 0 else { throw posix("fstat") }
        if twin.st_uid != info.st_uid || twin.st_gid != info.st_gid {
            // Not allowed for files of another user (apps installed by root): `copyfile` goes on too.
            guard fchown(output, info.st_uid, info.st_gid) == 0 || errno == EPERM else { throw posix("chown") }
        }
        guard fchmod(output, info.st_mode & 0o7777) == 0 else { throw posix("chmod") }
        guard fchflags(output, info.st_flags & keptFlags | UInt32(UF_COMPRESSED)) == 0 else { throw posix("chflags") }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_CRTIME) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_ACCTIME)
        var times = [info.st_birthtimespec, info.st_mtimespec, info.st_atimespec]
        guard fsetattrlist(output, &request, &times, MemoryLayout<timespec>.stride * times.count, 0) == 0 else {
            throw posix("set dates")
        }
        var final = stat()
        guard fstat(output, &final) == 0, final.st_size == info.st_size, final.st_mode == info.st_mode,
              final.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
            throw failure("the compressed copy lost its size, mode or date")
        }
        return UInt64(max(0, final.st_blocks)) * 512
    }

    // MARK: - Bytes

    private static func rounded(_ bytes: UInt64) -> UInt64 { (bytes + blockSize - 1) / blockSize * blockSize }

    private static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private static func header(type: UInt32, size: Int) -> [UInt8] {
        Array("fpmc".utf8) + bytes(type) + bytes(UInt64(size))
    }

    private static func setAttribute(_ file: Int32, _ name: String, _ value: [UInt8]) throws {
        guard fsetxattr(file, name, value, value.count, 0, XATTR_SHOWCOMPRESSION) == 0 else {
            throw posix("write \(name)")
        }
    }

    private static func readFully(_ file: Int32, _ target: UnsafeMutablePointer<UInt8>, _ count: Int, at offset: off_t) throws -> Int {
        var done = 0
        while done < count {
            let n = pread(file, target + done, count - done, offset + off_t(done))
            if n < 0 { if errno == EINTR { continue }; throw posix("read") }
            if n == 0 { break }
            done += n
        }
        return done
    }

    private static func writeFully(_ file: Int32, _ data: [UInt8], at offset: off_t) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = pwrite(file, raw.baseAddress! + done, raw.count - done, offset + off_t(done))
                if n < 0 { if errno == EINTR { continue }; throw posix("write") }
                done += n
            }
        }
    }

    private static func posix(_ step: String) -> NSError {
        let code = errno
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                       userInfo: [NSLocalizedDescriptionKey: "\(step): \(String(cString: strerror(code)))"])
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "FileCompression", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
