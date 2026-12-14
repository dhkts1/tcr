import Darwin
import Foundation

/// What a measured directory is to its row, decided by the caller, which sees
/// the row's top level (``DiskScanner`` walks a row one top-level child at a
/// time, so a change inside `target/` re-walks `target/` only).
public enum DiskPartRole: Equatable, Sendable {
    /// Source: build-output directories found inside become their own buckets.
    case source
    /// The row's `.git` directory.
    case git
    /// Build output from the top: every byte is Clean's.
    case build(BuildOutputKind)
}

/// Measures one directory. A protocol so the walk can be swapped without
/// touching the cache, the history replay or the panel: they only see ``DiskUsage``.
public protocol DirectorySizer: Sendable {
    /// Walks `path` and, unless `shallow`, everything under it on the same
    /// volume; `shallow` counts the directory's own non-directory entries only
    /// (a row's loose top-level files). Throws when `path` cannot be opened (a
    /// symlink included) or `isCancelled` turned true mid-walk.
    func measure(path: String, role: DiskPartRole, shallow: Bool, isCancelled: () -> Bool) throws -> DiskUsage
}

public struct DirectorySizerError: Error, Equatable, CustomStringConvertible {
    public let path: String
    public let errno: Int32

    public static func cancelled(_ path: String) -> Self { Self(path: path, errno: ECANCELED) }

    public var description: String {
        "cannot measure \(path): \(String(cString: strerror(errno)))"
    }
}

/// Directory names that are build output, as data. A cargo `target/` counts
/// only when it holds the `CACHEDIR.TAG` cargo writes, so a source folder that
/// happens to be called `target` is never offered to Clean.
public enum BuildOutputTable {
    public static func kind(name: String, directoryFD fd: Int32) -> BuildOutputKind? {
        switch name {
        case "target":
            return faccessat(fd, "CACHEDIR.TAG", F_OK, AT_SYMLINK_NOFOLLOW) == 0 ? .cargo : nil
        case ".build": return .swiftpm
        case "node_modules": return .node
        case ".next": return .next
        case "DerivedData": return .xcode
        default: return nil
        }
    }
}

/// The default sizer: `getattrlistbulk(2)`, one syscall per batch of
/// directory entries; no file is opened or read. The rules are ``DiskUsage``'s.
/// Symlinks are never followed (`O_NOFOLLOW` on every open, `FSOPT_NOFOLLOW`);
/// a directory on another volume is not entered.
public struct BulkAttributeSizer: DirectorySizer {
    public init() {}

    public func measure(
        path: String, role: DiskPartRole, shallow: Bool, isCancelled: () -> Bool
    ) throws -> DiskUsage {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DirectorySizerError(path: path, errno: errno) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw DirectorySizerError(path: path, errno: errno) }
        return try withoutActuallyEscaping(isCancelled) { isCancelled in
            var walk = BulkWalk(
                rootPath: path, rootDevice: st.st_dev, shallow: shallow, isCancelled: isCancelled)
            var bucket = BulkWalk.source
            switch role {
            case .source: break
            case .git: bucket = BulkWalk.git
            case .build(let kind):
                walk.buckets.append(BulkWalk.Bucket(relativePath: ".", kind: kind))
                bucket = 0
            }
            walk.walk(fd: fd, relativePath: "", bucket: bucket, depth: 0)
            if walk.cancelled { throw DirectorySizerError.cancelled(path) }
            return walk.finish()
        }
    }
}

/// One walk's running state, driven by one thread and dropped after it.
struct BulkWalk {
    static let source = -1
    static let git = -2
    static let maxDepth = 512

    struct Bucket {
        var relativePath: String
        var kind: BuildOutputKind
        var allocated: Int64 = 0
        var freed: Int64 = 0
    }

    /// An inode's names, or a full-clone group's members, seen so far.
    struct Group {
        var seen: Int
        let expected: Int
        let allocated: Int64
        let freed: Int64
        let bucket: Int
    }

    struct Entry {
        var name = ""
        var type: UInt32 = 0
        var device: dev_t = 0
        var modified: timespec?
        var flags: UInt32 = 0
        var fileID: UInt64 = 0
        var linkCount: UInt32 = 1
        var allocated: Int64 = 0
        var privateBytes: Int64?
        var cloneID: UInt64 = 0
        var extFlags: UInt64 = 0
        var cloneRefs: UInt32 = 0
        var error: UInt32 = 0
    }

    let rootPath: String
    let rootDevice: dev_t
    let shallow: Bool
    let isCancelled: () -> Bool
    var cancelled = false
    var directories = 0
    var buckets: [Bucket] = []
    var source = (allocated: Int64(0), freed: Int64(0))
    var gitBytes = (allocated: Int64(0), freed: Int64(0))
    var gitIsPointer = false
    var links: [UInt64: Group] = [:]
    var clones: [UInt64: Group] = [:]
    var newestSource: timespec?
    var newestAny: timespec?
    var counts = DiskFileCounts()
    private var buffer = [UInt8](repeating: 0, count: 128 * 1024)

    init(
        rootPath: String, rootDevice: dev_t, shallow: Bool = false,
        isCancelled: @escaping () -> Bool = { false }
    ) {
        self.rootPath = rootPath
        self.rootDevice = rootDevice
        self.shallow = shallow
        self.isCancelled = isCancelled
    }

    mutating func walk(fd: Int32, relativePath: String, bucket: Int, depth: Int) {
        directories += 1
        // Checked every 64 directories: a cancel lands within milliseconds
        // and costs nothing per entry.
        if directories % 64 == 0, isCancelled() { cancelled = true }
        if cancelled { return }
        for entry in read(fd: fd) {
            if entry.error != 0 {
                counts.unreadable += 1
                continue
            }
            let path = relativePath.isEmpty ? entry.name : relativePath + "/" + entry.name
            switch entry.type {
            case UInt32(VDIR.rawValue):
                if shallow { continue }
                guard entry.device == rootDevice else {
                    counts.otherVolume += 1
                    continue
                }
                let child = openat(fd, entry.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else {
                    counts.unreadable += 1
                    continue
                }
                defer { close(child) }
                guard depth < Self.maxDepth else {
                    counts.unreadable += 1
                    continue
                }
                var into = bucket
                if bucket == Self.source {
                    if depth == 0, entry.name == ".git" {
                        into = Self.git
                    } else if let kind = BuildOutputTable.kind(name: entry.name, directoryFD: child) {
                        buckets.append(Bucket(relativePath: path, kind: kind))
                        into = buckets.count - 1
                    }
                }
                walk(fd: child, relativePath: path, bucket: into, depth: depth + 1)
                if cancelled { return }
            case UInt32(VLNK.rawValue):
                counts.symlinks += 1
                if pointsOutside(fd: fd, name: entry.name, directory: relativePath) {
                    counts.externalSymlinks += 1
                }
                add(entry, bucket: bucket)
            default:
                var into = bucket
                if depth == 0, entry.name == ".git", bucket == Self.source {
                    // A worktree's `.git` is a file naming the main checkout's
                    // gitdir: the objects live there, not here.
                    gitIsPointer = true
                    into = Self.git
                }
                if entry.type == UInt32(VREG.rawValue) {
                    counts.files += 1
                    if entry.flags & UInt32(UF_COMPRESSED) != 0 { counts.compressed += 1 }
                    if entry.extFlags & UInt64(EF_IS_SPARSE) != 0 { counts.sparse += 1 }
                }
                note(entry.modified, bucket: into)
                add(entry, bucket: into)
            }
        }
    }

    mutating func note(_ modified: timespec?, bucket: Int) {
        guard let modified else { return }
        if newestAny.map({ Self.less($0, modified) }) ?? true { newestAny = modified }
        if bucket == Self.source, newestSource.map({ Self.less($0, modified) }) ?? true {
            newestSource = modified
        }
    }

    static func less(_ a: timespec, _ b: timespec) -> Bool {
        a.tv_sec != b.tv_sec ? a.tv_sec < b.tv_sec : a.tv_nsec < b.tv_nsec
    }

    /// One entry under the measured rules (``DiskUsage``).
    mutating func add(_ entry: Entry, bucket: Int) {
        let alloc = entry.allocated
        let compressed = entry.flags & UInt32(UF_COMPRESSED) != 0
        let mayShare = entry.extFlags & UInt64(EF_MAY_SHARE_BLOCKS) != 0
        // A decmpfs file reports PRIVATESIZE 0 (measured): its allocation is its own.
        let freed = compressed && !mayShare ? alloc : min(entry.privateBytes ?? alloc, alloc)
        if entry.type == UInt32(VREG.rawValue), entry.linkCount > 1 {
            if links[entry.fileID] == nil { counts.hardlinked += 1 }
            links[
                entry.fileID,
                default: Group(
                    seen: 0, expected: Int(entry.linkCount), allocated: alloc, freed: freed, bucket: bucket)
            ].seen += 1
            return
        }
        credit(bucket, allocated: alloc, freed: 0)
        let fullClone = entry.extFlags & UInt64(EF_SHARES_ALL_BLOCKS) != 0 && entry.cloneRefs > 1
        if fullClone {
            counts.cloned += 1
            clones[
                entry.cloneID,
                default: Group(
                    seen: 0, expected: Int(entry.cloneRefs), allocated: alloc, freed: alloc, bucket: bucket)
            ].seen += 1
            return
        }
        // Not shared, or a diverged clone: its private bytes are the lower bound.
        credit(bucket, allocated: 0, freed: freed)
    }

    mutating func credit(_ bucket: Int, allocated: Int64, freed: Int64) {
        switch bucket {
        case Self.source: source = (source.allocated + allocated, source.freed + freed)
        case Self.git: gitBytes = (gitBytes.allocated + allocated, gitBytes.freed + freed)
        default:
            buckets[bucket].allocated += allocated
            buckets[bucket].freed += freed
        }
    }

    /// Whether a symlink's target, resolved lexically against its own
    /// directory, lands outside the walk. Read with `readlinkat`, never followed.
    func pointsOutside(fd: Int32, name: String, directory: String) -> Bool {
        var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlinkat(fd, name, &target, Int(PATH_MAX))
        guard length > 0 else { return false }
        let text = String(decoding: target.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let base = directory.isEmpty ? rootPath : rootPath + "/" + directory
        let resolved = Self.normalize(text.hasPrefix("/") ? text : base + "/" + text)
        return !(resolved == rootPath || resolved.hasPrefix(rootPath + "/"))
    }

    /// `.` and `..` folded out of an absolute path without touching the disk.
    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    mutating func finish() -> DiskUsage {
        var partial: [SharedIdentity] = []
        for (key, inode) in links {
            credit(inode.bucket, allocated: inode.allocated, freed: 0)
            if inode.seen >= inode.expected {
                credit(inode.bucket, allocated: 0, freed: inode.freed)
            } else {
                partial.append(
                    .init(
                        kind: .link, key: key, seen: inode.seen, expected: inode.expected, bytes: inode.freed)
                )
            }
        }
        for (key, group) in clones {
            if group.seen >= group.expected {
                credit(group.bucket, allocated: 0, freed: group.freed)
            } else {
                partial.append(
                    .init(
                        kind: .clone, key: key, seen: group.seen, expected: group.expected, bytes: group.freed
                    ))
            }
        }
        var usage = DiskUsage()
        usage.buildOutputs = buckets.map {
            BuildOutput(
                relativePath: $0.relativePath, kind: $0.kind, allocated: $0.allocated, freed: $0.freed)
        }
        usage.git = gitBytes.allocated
        usage.gitIsPointer = gitIsPointer
        usage.allocated = source.allocated + gitBytes.allocated + buckets.reduce(0) { $0 + $1.allocated }
        usage.freed = source.freed + gitBytes.freed + buckets.reduce(0) { $0 + $1.freed }
        usage.newestSource = newestSource.map(Self.date)
        usage.newestAny = newestAny.map(Self.date)
        usage.counts = counts
        usage.setPartial(partial)
        return usage
    }

    static func date(_ t: timespec) -> Date {
        Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1_000_000_000)
    }

    // MARK: getattrlistbulk

    /// The `ATTR_*` macros import as `Int32` or `UInt32` by value; each is a
    /// bit in a 32-bit group.
    static func bit<T: BinaryInteger>(_ value: T) -> attrgroup_t {
        attrgroup_t(truncatingIfNeeded: value)
    }

    static var attributes: attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr =
            bit(ATTR_CMN_RETURNED_ATTRS) | bit(ATTR_CMN_NAME) | bit(ATTR_CMN_ERROR) | bit(ATTR_CMN_DEVID)
            | bit(ATTR_CMN_OBJTYPE) | bit(ATTR_CMN_MODTIME) | bit(ATTR_CMN_FLAGS) | bit(ATTR_CMN_FILEID)
        list.fileattr = bit(ATTR_FILE_LINKCOUNT) | bit(ATTR_FILE_ALLOCSIZE)
        // Read as extended common attributes because of FSOPT_ATTR_CMN_EXTENDED.
        list.forkattr =
            bit(ATTR_CMNEXT_PRIVATESIZE) | bit(ATTR_CMNEXT_CLONEID) | bit(ATTR_CMNEXT_EXT_FLAGS)
            | bit(ATTR_CMNEXT_CLONE_REFCNT)
        return list
    }

    mutating func read(fd: Int32) -> [Entry] {
        var list = Self.attributes
        var out: [Entry] = []
        let options = UInt64(FSOPT_NOFOLLOW) | UInt64(FSOPT_ATTR_CMN_EXTENDED)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                getattrlistbulk(fd, &list, raw.baseAddress, raw.count, options)
            }
            if count < 0 { counts.unreadable += 1 }
            if count <= 0 { return out }
            buffer.withUnsafeBytes { raw in
                var offset = 0
                for _ in 0..<Int(count) {
                    if let entry = Self.parse(raw, at: offset) { out.append(entry) }
                    offset += Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                }
            }
        }
    }

    /// One packed entry: attributes in bit order within each group, groups in
    /// the order common, volume, directory, file, extended common;
    /// `ATTR_CMN_ERROR` straight after the returned set. Fields are 4-byte
    /// aligned, so 8-byte ones are read unaligned.
    static func parse(_ raw: UnsafeRawBufferPointer, at start: Int) -> Entry? {
        var cursor = start + 4
        func take<T>(_ type: T.Type) -> T {
            defer { cursor += MemoryLayout<T>.size }
            return raw.loadUnaligned(fromByteOffset: cursor, as: T.self)
        }
        let returned = take(attribute_set_t.self)
        func has<T: BinaryInteger>(_ group: attrgroup_t, _ flag: T) -> Bool { group & bit(flag) != 0 }
        var entry = Entry()
        let common = returned.commonattr
        if has(common, ATTR_CMN_ERROR) { entry.error = take(UInt32.self) }
        if has(common, ATTR_CMN_NAME) {
            let at = cursor
            let reference = take(attrreference_t.self)
            let base = at + Int(reference.attr_dataoffset)
            let bytes = UnsafeRawBufferPointer(rebasing: raw[base..<(base + Int(reference.attr_length))])
            entry.name = String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        if has(common, ATTR_CMN_DEVID) { entry.device = take(dev_t.self) }
        if has(common, ATTR_CMN_OBJTYPE) { entry.type = take(UInt32.self) }
        if has(common, ATTR_CMN_MODTIME) { entry.modified = take(timespec.self) }
        if has(common, ATTR_CMN_FLAGS) { entry.flags = take(UInt32.self) }
        if has(common, ATTR_CMN_FILEID) { entry.fileID = take(UInt64.self) }
        let file = returned.fileattr
        if has(file, ATTR_FILE_LINKCOUNT) { entry.linkCount = take(UInt32.self) }
        if has(file, ATTR_FILE_ALLOCSIZE) { entry.allocated = take(Int64.self) }
        let ext = returned.forkattr
        if has(ext, ATTR_CMNEXT_PRIVATESIZE) { entry.privateBytes = take(Int64.self) }
        if has(ext, ATTR_CMNEXT_CLONEID) { entry.cloneID = take(UInt64.self) }
        if has(ext, ATTR_CMNEXT_EXT_FLAGS) { entry.extFlags = take(UInt64.self) }
        if has(ext, ATTR_CMNEXT_CLONE_REFCNT) { entry.cloneRefs = take(UInt32.self) }
        guard !entry.name.isEmpty, entry.name != ".", entry.name != ".." else { return nil }
        return entry
    }
}
