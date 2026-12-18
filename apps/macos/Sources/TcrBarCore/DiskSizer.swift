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
    /// How a class of directory is measured (Gil, 2026-12-14: "no need to go
    /// into huge folders like node_modules or stuff you know are worktrees").
    public enum Strategy: Equatable, Sendable {
        /// Walked once, then again only after FSEvents names something inside
        /// and the change has settled (an active build is not re-walked).
        case walkOnce
        /// A few dozen files are read first. bun and pnpm fill it by clone or
        /// hard link from their package cache, which deleting frees ~nothing
        /// of: then it is not walked at all. Re-measured when one of
        /// `lockfiles` beside it changes, never on events inside it.
        case sampleFirst(lockfiles: [String])
    }

    public struct Row: Sendable {
        public let name: String
        /// A file that must be inside for the name to count.
        public let marker: String?
        public let kind: BuildOutputKind
        public let strategy: Strategy
    }

    /// Adding a class of directory is a row here, not code.
    public static let rows: [Row] = [
        Row(name: "target", marker: "CACHEDIR.TAG", kind: .cargo, strategy: .walkOnce),
        Row(name: ".build", marker: nil, kind: .swiftpm, strategy: .walkOnce),
        Row(name: "DerivedData", marker: nil, kind: .xcode, strategy: .walkOnce),
        Row(name: ".next", marker: nil, kind: .next, strategy: .walkOnce),
        Row(
            name: "node_modules", marker: nil, kind: .node,
            strategy: .sampleFirst(lockfiles: [
                "bun.lock", "bun.lockb", "pnpm-lock.yaml", "package-lock.json", "yarn.lock",
            ])),
        // uv fills a .venv by clone from its cache, like bun and pnpm (a 3.22 GB
        // worktree measured to free 0.55 GB).
        Row(
            name: ".venv", marker: "pyvenv.cfg", kind: .venv,
            strategy: .sampleFirst(lockfiles: ["uv.lock", "poetry.lock", "Pipfile.lock", "requirements.txt"])),
    ]

    public static func row(name: String, directoryFD fd: Int32) -> Row? {
        rows.first { row in
            row.name == name && (row.marker.map { faccessat(fd, $0, F_OK, AT_SYMLINK_NOFOLLOW) == 0 } ?? true)
        }
    }

    public static func kind(name: String, directoryFD fd: Int32) -> BuildOutputKind? {
        row(name: name, directoryFD: fd)?.kind
    }

    public static func strategy(for kind: BuildOutputKind) -> Strategy {
        rows.first { $0.kind == kind }?.strategy ?? .walkOnce
    }
}

/// The default sizer: `getattrlistbulk(2)`, one syscall per batch of
/// directory entries; no file is opened or read. The rules are ``DiskUsage``'s.
/// Symlinks are never followed (`O_NOFOLLOW` on every open, `FSOPT_NOFOLLOW`);
/// a directory on another volume is not entered.
public struct BulkAttributeSizer: DirectorySizer {
    /// Entries one walk reads before it stops and reports a lower bound
    /// ("at least"). The background never grinds through a million-file tree;
    /// the exact walk of one row is on demand, with no limit.
    public let entryLimit: Int
    /// Sample `node_modules` and skip one filled from a package cache.
    public let sampleDependencies: Bool

    public static let backgroundEntryLimit = 200_000

    public init(entryLimit: Int = BulkAttributeSizer.backgroundEntryLimit, sampleDependencies: Bool = true) {
        self.entryLimit = entryLimit
        self.sampleDependencies = sampleDependencies
    }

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
            walk.entryLimit = entryLimit
            walk.sampleDependencies = sampleDependencies
            var bucket = BulkWalk.source
            switch role {
            case .source: break
            case .git: bucket = BulkWalk.git
            case .build(let kind):
                walk.buckets.append(BulkWalk.Bucket(relativePath: ".", kind: kind))
                bucket = 0
                if kind == .node, sampleDependencies, BulkWalk.isFromPackageCache(fd: fd) {
                    walk.buckets[0].fromPackageCache = true
                    return walk.finish()
                }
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
        var fromPackageCache = false
    }

    /// An inode's names, or a full-clone group's members, seen so far.
    struct Group {
        var seen: Int
        let expected: Int
        let allocated: Int64
        let freed: Int64
        let bucket: Int
        /// A hard-linked inode that is also a full clone: its clone group, by id
        /// and reference count, resolved once the link is.
        var clone: (id: UInt64, references: Int)?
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
    var entries = 0
    var entryLimit = Int.max
    var sampleDependencies = false
    var truncated = false
    /// Repositories found inside, relative paths: each is its own row, not walked here.
    var nestedRepos: [String] = []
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
        if cancelled || truncated { return }
        for entry in read(fd: fd) {
            entries += 1
            if entries > entryLimit {
                truncated = true
                return
            }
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
                if bucket != Self.git, faccessat(child, ".git", F_OK, AT_SYMLINK_NOFOLLOW) == 0 {
                    // Another repository: its own row, never walked from outside.
                    if nestedRepos.count < 32 { nestedRepos.append(path) }
                    continue
                }
                var into = bucket
                if bucket == Self.source {
                    if depth == 0, entry.name == ".git" {
                        into = Self.git
                    } else if let kind = BuildOutputTable.kind(name: entry.name, directoryFD: child) {
                        buckets.append(Bucket(relativePath: path, kind: kind))
                        into = buckets.count - 1
                        if kind == .node, sampleDependencies, Self.isFromPackageCache(fd: child) {
                            buckets[into].fromPackageCache = true
                            continue
                        }
                    }
                }
                walk(fd: child, relativePath: path, bucket: into, depth: depth + 1)
                if cancelled || truncated { return }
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

    /// Package files, sampled: 90% or more hard links or full clones means a
    /// bun, pnpm or uv install, whose blocks belong to the package store and
    /// which deleting frees about nothing.
    ///
    /// Only files inside packages count. The folder's own top-level files and
    /// pnpm's metadata (`.pnpm/lock.yaml`, `.modules.yaml`) are real private
    /// files in an install made of clones, and a sampler that met them first
    /// called a pnpm 10 install (every package file a clone of
    /// `~/Library/pnpm/store`, refcount 105 to 254) real, so each 1.8 GB of
    /// clones was walked (2026-12-15). With a `.pnpm` folder the sample is
    /// taken from `.pnpm/<pkg>/node_modules/<pkg>/...`; otherwise from inside
    /// the folder's subfolders; in a virtualenv (`pyvenv.cfg`), from its
    /// package folders (``venvPackages(under:probe:)``). Symlinks are never counted. Up to 64 files
    /// over at most 128 folders (a few `getattrlistbulk` calls), and at least
    /// 32 before deciding: fewer reads as real copies.
    static func isFromPackageCache(fd: Int32) -> Bool {
        var probe = BulkWalk(rootPath: "", rootDevice: 0)
        // A fresh descriptor: a `dup` shares the directory offset, and sampling
        // through it consumed the listing the walk then read as empty.
        let top = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard top >= 0 else { return false }
        defer { close(top) }
        let pnpm = faccessat(top, ".pnpm", F_OK, AT_SYMLINK_NOFOLLOW) == 0
        // Folders to read, as paths under the top, opened one at a time when
        // read: a folder of a thousand packages lists them, it does not open
        // them all. The starts are each package's own folder, never the top.
        var queue: [String] = []
        var head = 0
        if faccessat(top, "pyvenv.cfg", F_OK, AT_SYMLINK_NOFOLLOW) == 0 {
            queue = Self.venvPackages(under: top, probe: &probe)
        } else if let starts = Self.subfolders(of: pnpm ? ".pnpm" : ".", under: top, probe: &probe) {
            queue = starts.map { pnpm ? ".pnpm/" + $0 + "/node_modules" : $0 }
        }
        var files = 0
        var shared = 0
        var folders = 0
        while files < 64, folders < 128, head < queue.count {
            let path = queue[head]
            head += 1
            folders += 1
            let directory = openat(top, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { continue }
            for entry in probe.read(fd: directory) where files < 64 {
                if entry.type == UInt32(VDIR.rawValue) {
                    if queue.count < 4_096 { queue.append(path + "/" + entry.name) }
                } else if entry.type == UInt32(VREG.rawValue) {
                    files += 1
                    let fullClone = entry.extFlags & UInt64(EF_SHARES_ALL_BLOCKS) != 0 && entry.cloneRefs > 1
                    if entry.linkCount > 1 || fullClone { shared += 1 }
                }
            }
            close(directory)
        }
        return files >= 32 && shared * 10 >= files * 9
    }

    /// A virtualenv's package folders, `lib/python*/site-packages/<pkg>`.
    ///
    /// uv clones each package file from its cache, but writes the venv's
    /// `bin/` scripts and each `*.dist-info` folder itself, and a venv lists
    /// those first: sampling from the top read only them, so all 1431 venvs on
    /// a live Mac read as real copies and none was ever sized (2026-12-18),
    /// while measured ones of 157, 228 and 705 MB freed 1 to 2% of that.
    private static func venvPackages(under top: Int32, probe: inout BulkWalk) -> [String] {
        var out: [String] = []
        for python in subfolders(of: "lib", under: top, probe: &probe) ?? [] where python.hasPrefix("python")
        {
            let site = "lib/" + python + "/site-packages"
            for name in subfolders(of: site, under: top, probe: &probe) ?? []
            where !name.hasSuffix(".dist-info") && name != "__pycache__" {
                out.append(site + "/" + name)
            }
        }
        return out
    }

    /// The names of the folders in `path` (relative to `top`).
    private static func subfolders(of path: String, under top: Int32, probe: inout BulkWalk) -> [String]? {
        let directory = openat(top, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        return probe.read(fd: directory).filter { $0.type == UInt32(VDIR.rawValue) }.map(\.name)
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
        let fullClone = entry.extFlags & UInt64(EF_SHARES_ALL_BLOCKS) != 0 && entry.cloneRefs > 1
        if entry.type == UInt32(VREG.rawValue), entry.linkCount > 1 {
            if links[entry.fileID] == nil { counts.hardlinked += 1 }
            links[
                entry.fileID,
                default: Group(
                    seen: 0, expected: Int(entry.linkCount), allocated: alloc, freed: freed, bucket: bucket,
                    clone: fullClone ? (entry.cloneID, Int(entry.cloneRefs)) : nil)
            ].seen += 1
            return
        }
        credit(bucket, allocated: alloc, freed: 0)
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
            if inode.seen >= inode.expected, let clone = inode.clone {
                // Every name is here; the inode now counts once in its clone group.
                counts.cloned += 1
                clones[
                    clone.id,
                    default: Group(
                        seen: 0, expected: clone.references, allocated: inode.allocated,
                        freed: inode.allocated,
                        bucket: inode.bucket)
                ].seen += 1
            } else if inode.seen >= inode.expected {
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
            var output = BuildOutput(
                relativePath: $0.relativePath, kind: $0.kind, allocated: $0.allocated, freed: $0.freed)
            if $0.fromPackageCache { output.fromPackageCache = true }
            return output
        }
        usage.truncated = truncated
        usage.nestedRepos = nestedRepos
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
