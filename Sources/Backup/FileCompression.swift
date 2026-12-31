import Foundation
import Darwin
import Compression

/// Transparent compression (decmpfs, what `ditto --hfsCompression` produces) of a copy just made
/// in the backup store: macOS decompresses it on every read, so size, dates and contents look
/// the same to every program. Design and measurements: docs/COMPRESSION.md.
///
/// Only ever called on a fresh copy inside the running snapshot, never on a source. The compressed
/// twin is built beside the copy, read back and compared, then renamed over it: whatever fails
/// before the rename leaves the plain copy untouched.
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

    /// Compresses the plain copy at `path`. Nil when it is not worth it (small, already
    /// compressed, too little gained); throws when something failed. Either way the plain copy stays.
    static func compress(_ path: String) throws -> Saved? {
        guard !compressedExtensions.contains((path as NSString).pathExtension.lowercased()) else { return nil }
        // Size first: opening each of the many tiny files costs more than looking at it.
        var plain = stat()
        guard lstat(path, &plain) == 0 else { throw posix("lstat") }
        guard plain.st_size >= off_t(minimumSize) else { return nil }
        let input = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw posix("open") }
        defer { close(input) }
        guard fstat(input, &plain) == 0 else { throw posix("fstat") }
        // Flags beyond the harmless "hidden" (locked, already compressed, only in the cloud…) and
        // files with other links or a resource fork of their own are left as they are.
        guard plain.st_mode & S_IFMT == S_IFREG, plain.st_nlink == 1,
              plain.st_flags & ~UInt32(UF_HIDDEN | UF_NODUMP) == 0,
              plain.st_size <= off_t(maximumSize),
              fgetxattr(input, resourceForkName, nil, 0, 0, 0) < 0 else { return nil }

        let temporary = URL(fileURLWithPath: path).deletingLastPathComponent().path + "/.mb4d-" + UUID().uuidString
        let output = open(temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw posix("create") }
        var renamed = false
        defer {
            close(output)
            if !renamed { unlink(temporary) }
        }
        guard try writeCompressed(from: input, size: Int(plain.st_size), to: output, path: temporary) else { return nil }
        guard fchflags(output, UInt32(UF_COMPRESSED)) == 0 else { throw posix("chflags") }
        try verify(output, against: input, size: Int(plain.st_size))
        let stored = try copyMetadata(from: input, plain, to: output)
        guard rename(temporary, path) == 0 else { throw posix("rename") }
        renamed = true
        return Saved(logicalBytes: UInt64(plain.st_size), plainBytes: rounded(UInt64(plain.st_size)), storedBytes: stored)
    }

    /// Writes the compressed data as extended attributes of the empty `output`. Returns
    /// false when the saving is too small.
    private static func writeCompressed(from input: Int32, size: Int, to output: Int32, path: String) throws -> Bool {
        let chunks = (size + chunkSize - 1) / chunkSize
        let source = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        // One byte more for the marker of a stored chunk.
        let packed = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize + 1)
        let scratch = UnsafeMutableRawPointer.allocate(
            byteCount: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE), alignment: 16)
        defer { source.deallocate(); packed.deallocate(); scratch.deallocate() }

        func pack(_ index: Int) throws -> Int {
            let count = min(chunkSize, size - index * chunkSize)
            guard try readFully(input, source, count, at: off_t(index * chunkSize)) == count else {
                throw failure("the copy changed while it was read")
            }
            let length = compression_encode_buffer(packed, count, source, count, scratch, COMPRESSION_LZFSE)
            if length > 0 && length < count { return length }
            packed[0] = storedMarker
            memcpy(packed + 1, source, count)
            return count + 1
        }

        var fork: Int32 = -1
        defer { if fork >= 0 { close(fork) } }
        var offsets: [UInt32] = [UInt32((chunks + 1) * 4)]
        offsets.reserveCapacity(chunks + 1)
        var buffer: [UInt8] = []
        var flushed = off_t(offsets[0])
        func flush() throws {
            guard !buffer.isEmpty else { return }
            try writeFully(fork, buffer, at: flushed)
            flushed += off_t(buffer.count)
            buffer.removeAll(keepingCapacity: true)
        }
        for index in 0..<chunks {
            let length = try pack(index)
            if chunks == 1, headerSize + length <= maximumInlineSize {
                var attribute = header(type: inlineLZFSE, size: size)
                attribute.append(contentsOf: UnsafeBufferPointer(start: packed, count: length))
                try setAttribute(output, attributeName, attribute)
                return true
            }
            buffer.append(contentsOf: UnsafeBufferPointer(start: packed, count: length))
            offsets.append(offsets[index] + UInt32(length))
            if index + 1 == min(trialChunks, chunks) {
                let read = min(size, (index + 1) * chunkSize)
                guard Double(offsets[index + 1]) <= Double(read) * (1 - minimumSaving) else { return false }
                fork = open(path + "/..namedfork/rsrc", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                guard fork >= 0 else { throw posix("open resource fork") }
            }
            if fork >= 0, buffer.count >= 1_048_576 { try flush() }
        }
        let total = UInt64(offsets[chunks])
        guard Double(rounded(total)) <= Double(rounded(UInt64(size))) * (1 - minimumSaving) else { return false }
        try flush()
        try writeFully(fork, offsets.flatMap { bytes($0) }, at: 0)
        try setAttribute(output, attributeName, header(type: resourceForkLZFSE, size: size))
        return true
    }

    /// Reads the compressed twin through macOS and compares it with the plain copy.
    private static func verify(_ compressed: Int32, against plain: Int32, size: Int) throws {
        var info = stat()
        guard fstat(compressed, &info) == 0 else { throw posix("fstat") }
        guard info.st_size == off_t(size), info.st_flags & UInt32(UF_COMPRESSED) != 0 else {
            throw failure("macOS did not accept the compressed copy")
        }
        let length = 1_048_576
        let a = UnsafeMutablePointer<UInt8>.allocate(capacity: length)
        let b = UnsafeMutablePointer<UInt8>.allocate(capacity: length)
        defer { a.deallocate(); b.deallocate() }
        var offset = 0
        while offset < size {
            let count = min(length, size - offset)
            guard try readFully(compressed, a, count, at: off_t(offset)) == count,
                  try readFully(plain, b, count, at: off_t(offset)) == count, memcmp(a, b, count) == 0 else {
                throw failure("the compressed copy does not read back identical")
            }
            offset += count
        }
    }

    /// Attributes, ACL, group, mode, flags and the exact dates of the plain copy; dates last.
    /// Returns the space the compressed copy takes.
    private static func copyMetadata(from plain: Int32, _ info: stat, to output: Int32) throws -> UInt64 {
        // COPYFILE_ACL | COPYFILE_XATTR = 0x05: metadata only, never a clone flag.
        guard fcopyfile(plain, output, nil, copyfile_flags_t(UInt32(0x05))) == 0 else { throw posix("copy attributes") }
        var twin = stat()
        guard fstat(output, &twin) == 0 else { throw posix("fstat") }
        if twin.st_uid != info.st_uid || twin.st_gid != info.st_gid {
            guard fchown(output, info.st_uid, info.st_gid) == 0 else { throw posix("chown") }
        }
        guard fchmod(output, info.st_mode & 0o7777) == 0 else { throw posix("chmod") }
        guard fchflags(output, info.st_flags | UInt32(UF_COMPRESSED)) == 0 else { throw posix("chflags") }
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
