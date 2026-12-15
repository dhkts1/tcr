import Foundation

/// The places the Disk tab measures. Each is an identity colour in the panel,
/// never a status hue (the Disk tab mockup, `--root-wt` and siblings).
public enum DiskRootKind: String, Codable, CaseIterable, Sendable {
    /// `~/worktrees`: one row per worktree.
    case worktrees
    /// `~/personal`, `~/git`: one row per checkout. Never offered Remove.
    case checkouts
    /// `CARGO_TARGET_DIR` roots: one row per target directory, all build output.
    case targets
    /// `~/Library/Caches`, `~/.cache`, `~/.agent-browser` and the per-user temp
    /// folders: one row per entry or per group of look-alike entries.
    case caches
}

/// What made a directory build output, which is what Clean deletes and the
/// only thing it deletes.
public enum BuildOutputKind: String, Codable, Sendable {
    /// `target/` holding the `CACHEDIR.TAG` cargo writes.
    case cargo
    /// `.build/`, SwiftPM.
    case swiftpm
    /// `node_modules/`.
    case node
    /// `.next/`, Next.js.
    case next
    /// `DerivedData/`, Xcode.
    case xcode
    /// `.venv/` holding a `pyvenv.cfg`, Python.
    case venv
    /// A row whose whole directory is regenerable: a target root or a cache.
    case whole
}

/// One directory of build output inside a row, with what deleting it frees.
public struct BuildOutput: Codable, Equatable, Sendable {
    /// Relative to the row's own directory; `.` when the whole row is build output.
    public var relativePath: String
    public var kind: BuildOutputKind
    public var allocated: Int64
    public var freed: Int64
    /// Filled by clone or hard link from a package cache (bun, pnpm), so it was
    /// sampled and not walked: deleting it frees about nothing, and its size
    /// is not known. `nil` when walked.
    public var fromPackageCache: Bool?
    /// A dependency folder (`node_modules`, `.venv`) of real copies, which a
    /// background pass does not walk (one could take 3 to 20 s of kernel
    /// time, 2026-12-15). "Measure freed" walks it. `nil` when sized.
    public var notSized: Bool?

    public init(relativePath: String, kind: BuildOutputKind, allocated: Int64, freed: Int64) {
        self.relativePath = relativePath
        self.kind = kind
        self.allocated = allocated
        self.freed = freed
    }
}

/// What a walk saw that changes how its numbers read.
public struct DiskFileCounts: Codable, Equatable, Sendable {
    public var files = 0
    public var symlinks = 0
    /// Symlinks whose target resolves outside the walk. Never followed, never
    /// counted, never touched by Remove or Clean; the row is marked.
    public var externalSymlinks = 0
    /// Inodes with more than one name.
    public var hardlinked = 0
    /// Files in a full-clone group (`EF_SHARES_ALL_BLOCKS`, `CLONE_REFCNT > 1`).
    public var cloned = 0
    public var sparse = 0
    /// `UF_COMPRESSED` (decmpfs) files.
    public var compressed = 0
    /// Entries the walk could not read (permission, a vanished file).
    public var unreadable = 0
    /// Directories on another volume, not entered.
    public var otherVolume = 0

    public init() {}

    static func + (a: Self, b: Self) -> Self {
        var c = a
        c.files += b.files
        c.symlinks += b.symlinks
        c.externalSymlinks += b.externalSymlinks
        c.hardlinked += b.hardlinked
        c.cloned += b.cloned
        c.sparse += b.sparse
        c.compressed += b.compressed
        c.unreadable += b.unreadable
        c.otherVolume += b.otherVolume
        return c
    }
}

/// An inode or a full-clone group only partly inside a walk: its blocks are
/// freed only by a set that holds all of its names. Kept so sets of walks can
/// be combined (``DiskUsage/combined(_:)``) without walking again.
public struct SharedIdentity: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Key is `ATTR_CMN_FILEID`; `expected` is the link count.
        case link
        /// Key is `ATTR_CMNEXT_CLONEID`; `expected` is `CLONE_REFCNT`.
        case clone
    }

    public var kind: Kind
    public var key: UInt64
    public var seen: Int
    public var expected: Int
    public var bytes: Int64
}

/// One walk's measured size, or several walks combined.
///
/// The two numbers follow the measured table from 2026-12-14 (validated to
/// within 8 KiB of the free-space delta on a mixed fixture):
///
/// - `allocated` is what `du -sk` says: `ATTR_FILE_ALLOCSIZE` over files and
///   symlinks, a hard-linked inode once per walk, a clone at its full size.
/// - `freed` is a guaranteed lower bound on what deleting the walked set
///   gives back: `ATTR_CMNEXT_PRIVATESIZE` (the allocation for a compressed
///   file, whose private size reads 0), a hard link only when every name is in
///   the set, a full-clone group's blocks only when every member is.
///
/// Freed belongs to a SET, not a row: five launch copies of an updated app
/// each free 0 alone and 1.57 GB together. So the identities a walk holds only
/// in part are kept (capped at ``identityCap``, largest first) and
/// ``combined(_:)`` resolves them across a set. If the cap was hit,
/// `freedIsLowerBound` says the panel shows "at least".
public struct DiskUsage: Codable, Equatable, Sendable {
    public static let identityCap = 256

    public var allocated: Int64 = 0
    public var freed: Int64 = 0
    public var buildOutputs: [BuildOutput] = []
    /// Bytes under the row's `.git`: the object store for a checkout, a few
    /// bytes for a worktree, whose `.git` is a pointer file.
    public var git: Int64 = 0
    /// The row's `.git` is a file, so its objects live in the main checkout's
    /// `.git` and removing the row frees none of them.
    public var gitIsPointer = false
    /// Newest modification outside build output and `.git`.
    public var newestSource: Date?
    /// Newest modification anywhere.
    public var newestAny: Date?
    public var counts = DiskFileCounts()
    public var partial: [SharedIdentity] = []
    /// Some partial identities were dropped at the cap; `freed` is a lower bound.
    public var freedIsLowerBound = false
    /// The walk stopped at ``BulkAttributeSizer/entryLimit``: every figure is
    /// a lower bound ("at least X") until the row is measured exactly.
    public var truncated = false
    /// Repositories found inside, relative paths: each is its own row.
    public var nestedRepos: [String] = []

    public init() {}

    public var shared: Int64 { allocated - freed }
    public var buildOutputFreed: Int64 { buildOutputs.reduce(0) { $0 + $1.freed } }
    public var buildOutputAllocated: Int64 { buildOutputs.reduce(0) { $0 + $1.allocated } }

    /// Several walks as one set: sizes add, and an identity whose names are
    /// all in the set is freed once. A row is its parts combined; a headline,
    /// a group or a batch is its rows combined.
    ///
    /// Each part's `relativePath` prefix is added to its build-output paths.
    public static func combined(_ parts: [(prefix: String, usage: DiskUsage)]) -> DiskUsage {
        var out = DiskUsage()
        var open: [String: SharedIdentity] = [:]
        for (prefix, part) in parts {
            out.allocated += part.allocated
            out.freed += part.freed
            out.git += part.git
            out.gitIsPointer = out.gitIsPointer || part.gitIsPointer
            out.counts = out.counts + part.counts
            out.freedIsLowerBound = out.freedIsLowerBound || part.freedIsLowerBound
            out.truncated = out.truncated || part.truncated
            out.nestedRepos += part.nestedRepos.map { prefix.isEmpty ? $0 : prefix + "/" + $0 }
            out.newestSource = latest(out.newestSource, part.newestSource)
            out.newestAny = latest(out.newestAny, part.newestAny)
            out.buildOutputs += part.buildOutputs.map {
                var b = $0
                if !prefix.isEmpty {
                    b.relativePath = $0.relativePath == "." ? prefix : prefix + "/" + $0.relativePath
                }
                return b
            }
            for identity in part.partial {
                let id = identity.kind.rawValue + String(identity.key)
                if var known = open[id] {
                    known.seen += identity.seen
                    open[id] = known
                } else {
                    open[id] = identity
                }
            }
        }
        for (id, identity) in open where identity.seen >= identity.expected {
            out.freed += identity.bytes
            open[id] = nil
        }
        out.setPartial(Array(open.values))
        return out
    }

    /// Keeps the largest identities up to the cap; past it, `freed` is a lower bound.
    mutating func setPartial(_ identities: [SharedIdentity]) {
        guard identities.count > Self.identityCap else {
            partial = identities.sorted { $0.bytes > $1.bytes }
            return
        }
        partial = Array(identities.sorted { $0.bytes > $1.bytes }.prefix(Self.identityCap))
        freedIsLowerBound = true
    }

    static func latest(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) {
        case (nil, _): return b
        case (_, nil): return a
        case (let a?, let b?): return max(a, b)
        }
    }
}

/// A row before it is measured: where it is and what it is.
public struct DiskItemRef: Codable, Hashable, Sendable {
    /// Canonical (`realpath`) path, which is also what FSEvents reports. For a
    /// group of look-alike entries, the first member's path.
    public var path: String
    public var kind: DiskRootKind
    public var name: String
    /// A group's members (the suffix-stripped look-alikes), empty for a plain row.
    public var members: [String]
    /// How many members the row had when listed; kept in the cache, which does
    /// not keep the list itself (a heap of launch copies is hundreds of paths).
    public var memberCount: Int
    /// The entry is a symlink to another row (`~/git/x` -> `~/personal/x`):
    /// listed so it is visible, never measured twice.
    public var linkTarget: String?

    public init(
        path: String, kind: DiskRootKind, name: String, members: [String] = [], linkTarget: String? = nil
    ) {
        self.path = path
        self.kind = kind
        self.name = name
        self.members = members
        self.memberCount = members.count
        self.linkTarget = linkTarget
    }

    /// Every directory the row stands for.
    public var paths: [String] { members.isEmpty ? [path] : members }

    /// A group read from the cache has its count but not its list until the
    /// listing at the opening restores it: nothing acts on it before then.
    public var membersLoaded: Bool { memberCount == 0 || !members.isEmpty }
}

// MARK: Compact coding

/// The cache holds hundreds of these, nearly all of whose fields are zero or
/// empty; writing only the rest keeps `disk.json` small. Absent means zero.
extension DiskUsage {
    /// Per part in `disk.json`. Partial identities are kept largest first, so
    /// the 16 kept carry most of what a set could still free; past them,
    /// freed reads as a lower bound.
    static let cachedIdentities = 16
    static let cachedBuildOutputs = 8
}

extension DiskUsage {
    enum CodingKeys: String, CodingKey {
        case allocated, freed, buildOutputs, git, gitIsPointer, newestSource, newestAny, counts, partial
        case freedIsLowerBound, truncated, nestedRepos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allocated = try c.decodeIfPresent(Int64.self, forKey: .allocated) ?? 0
        freed = try c.decodeIfPresent(Int64.self, forKey: .freed) ?? 0
        buildOutputs = try c.decodeIfPresent([BuildOutput].self, forKey: .buildOutputs) ?? []
        git = try c.decodeIfPresent(Int64.self, forKey: .git) ?? 0
        gitIsPointer = try c.decodeIfPresent(Bool.self, forKey: .gitIsPointer) ?? false
        newestSource = try c.decodeIfPresent(Date.self, forKey: .newestSource)
        newestAny = try c.decodeIfPresent(Date.self, forKey: .newestAny)
        counts = try c.decodeIfPresent(DiskFileCounts.self, forKey: .counts) ?? DiskFileCounts()
        partial = try c.decodeIfPresent([SharedIdentity].self, forKey: .partial) ?? []
        freedIsLowerBound = try c.decodeIfPresent(Bool.self, forKey: .freedIsLowerBound) ?? false
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        nestedRepos = try c.decodeIfPresent([String].self, forKey: .nestedRepos) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if allocated != 0 { try c.encode(allocated, forKey: .allocated) }
        if freed != 0 { try c.encode(freed, forKey: .freed) }
        // The cache keeps the largest few: Clean re-walks exactly when it acts.
        if !buildOutputs.isEmpty {
            let largest = buildOutputs.sorted { $0.allocated > $1.allocated }.prefix(Self.cachedBuildOutputs)
            try c.encode(Array(largest), forKey: .buildOutputs)
        }
        if git != 0 { try c.encode(git, forKey: .git) }
        if gitIsPointer { try c.encode(true, forKey: .gitIsPointer) }
        try c.encodeIfPresent(newestSource, forKey: .newestSource)
        try c.encodeIfPresent(newestAny, forKey: .newestAny)
        if counts != DiskFileCounts() { try c.encode(counts, forKey: .counts) }
        if !partial.isEmpty { try c.encode(Array(partial.prefix(Self.cachedIdentities)), forKey: .partial) }
        if freedIsLowerBound || partial.count > Self.cachedIdentities {
            try c.encode(true, forKey: .freedIsLowerBound)
        }
        if truncated { try c.encode(true, forKey: .truncated) }
        if !nestedRepos.isEmpty { try c.encode(nestedRepos, forKey: .nestedRepos) }
    }
}

extension DiskFileCounts {
    enum CodingKeys: String, CodingKey {
        case files, symlinks, externalSymlinks, hardlinked, cloned, sparse, compressed, unreadable,
            otherVolume
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read(_ key: CodingKeys) throws -> Int { try c.decodeIfPresent(Int.self, forKey: key) ?? 0 }
        files = try read(.files)
        symlinks = try read(.symlinks)
        externalSymlinks = try read(.externalSymlinks)
        hardlinked = try read(.hardlinked)
        cloned = try read(.cloned)
        sparse = try read(.sparse)
        compressed = try read(.compressed)
        unreadable = try read(.unreadable)
        otherVolume = try read(.otherVolume)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let fields: [(CodingKeys, Int)] = [
            (.files, files), (.symlinks, symlinks), (.externalSymlinks, externalSymlinks),
            (.hardlinked, hardlinked),
            (.cloned, cloned), (.sparse, sparse), (.compressed, compressed), (.unreadable, unreadable),
            (.otherVolume, otherVolume),
        ]
        for (key, value) in fields where value != 0 { try c.encode(value, forKey: key) }
    }
}

extension DiskItemRef {
    enum CodingKeys: String, CodingKey { case path, kind, name, memberCount, linkTarget }

    /// Members are not cached: the listing at each opening restores them.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        kind = try c.decode(DiskRootKind.self, forKey: .kind)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? (path as NSString).lastPathComponent
        members = []
        memberCount = try c.decodeIfPresent(Int.self, forKey: .memberCount) ?? 0
        linkTarget = try c.decodeIfPresent(String.self, forKey: .linkTarget)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(path, forKey: .path)
        try c.encode(kind, forKey: .kind)
        if name != (path as NSString).lastPathComponent { try c.encode(name, forKey: .name) }
        if memberCount > 0 { try c.encode(memberCount, forKey: .memberCount) }
        try c.encodeIfPresent(linkTarget, forKey: .linkTarget)
    }
}

/// A row as the tab shows it and the cache keeps it.
///
/// `size` is one directory-statistics call (``DiskDirStats``), `du`'s number,
/// never what deleting frees: that is ``DiskScanner/measureFreed(_:isCancelled:)``,
/// on demand for the selected set.
public struct DiskItem: Codable, Equatable, Identifiable, Sendable {
    public var ref: DiskItemRef
    /// The newest of the row's staleness signals (its folder, its git index,
    /// HEAD and its log, its build folders, their lockfiles): "touched", and
    /// what "idle N days" counts from.
    public var touched: Date
    public var size: Int64?
    public var method: DiskDirStats.Method?
    public var scannedAt: Date?
    /// `touched` when `size` was read: a newer signal makes the row stale.
    public var signalAtScan: Date?
    /// Tracked files' logical size from the git index: an estimate, labelled
    /// as one, never walked.
    public var sourceEstimate: Int64?
    /// Build-output folders inside, each sized by one call. `freed` is 0 here:
    /// it is known only on demand.
    public var buildOutputs: [BuildOutput] = []
    /// Repositories at the row's top level, relative: each is its own row.
    public var nested: [String]?
    /// Re-size before trusting `size`: a signal moved, it is old, or a live
    /// event named it.
    public var stale = true
    /// When a live event last named the row; a row changed within the settle
    /// time is being written to and is not re-sized yet.
    public var changedAt: Date?

    public init(ref: DiskItemRef, touched: Date) {
        self.ref = ref
        self.touched = touched
    }

    public var id: String { ref.path }
}

extension DiskItem {
    enum CodingKeys: String, CodingKey {
        case ref, touched, size, method, scannedAt, signalAtScan, sourceEstimate, buildOutputs,
            nested
        case stale, changedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ref = try c.decode(DiskItemRef.self, forKey: .ref)
        func date(_ key: CodingKeys) throws -> Date? {
            try c.decodeIfPresent(Int64.self, forKey: key).map {
                Date(timeIntervalSince1970: TimeInterval($0))
            }
        }
        touched = try date(.touched) ?? .distantPast
        size = try c.decodeIfPresent(Int64.self, forKey: .size)
        method =
            try c.decodeIfPresent(DiskDirStats.Method.self, forKey: .method)
            ?? (size == nil ? nil : .dirStats)
        scannedAt = try date(.scannedAt)
        signalAtScan = try date(.signalAtScan) ?? (scannedAt == nil ? nil : touched)
        sourceEstimate = try c.decodeIfPresent(Int64.self, forKey: .sourceEstimate)
        buildOutputs = try c.decodeIfPresent([BuildOutput].self, forKey: .buildOutputs) ?? []
        nested = try c.decodeIfPresent([String].self, forKey: .nested)
        stale = try c.decodeIfPresent(Bool.self, forKey: .stale) ?? false
        changedAt = try date(.changedAt)
    }

    /// Dates as whole seconds since 1970, and nothing that is empty, false or
    /// equal to `touched`: the cache holds a row per worktree, checkout and
    /// cache entry.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func date(_ value: Date?, _ key: CodingKeys) throws {
            guard let value, value != .distantPast else { return }
            try c.encode(Int64(value.timeIntervalSince1970), forKey: key)
        }
        try c.encode(ref, forKey: .ref)
        try date(touched, .touched)
        try c.encodeIfPresent(size, forKey: .size)
        if method != .dirStats { try c.encodeIfPresent(method, forKey: .method) }
        try date(scannedAt, .scannedAt)
        if signalAtScan != touched { try date(signalAtScan, .signalAtScan) }
        try c.encodeIfPresent(sourceEstimate, forKey: .sourceEstimate)
        if !buildOutputs.isEmpty { try c.encode(buildOutputs, forKey: .buildOutputs) }
        if let nested, !nested.isEmpty { try c.encode(nested, forKey: .nested) }
        if stale { try c.encode(true, forKey: .stale) }
        try date(changedAt, .changedAt)
    }
}

extension BuildOutput {
    enum CodingKeys: String, CodingKey {
        case relativePath, kind, allocated, freed, fromPackageCache, notSized
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        relativePath = try c.decode(String.self, forKey: .relativePath)
        kind = try c.decode(BuildOutputKind.self, forKey: .kind)
        allocated = try c.decodeIfPresent(Int64.self, forKey: .allocated) ?? 0
        freed = try c.decodeIfPresent(Int64.self, forKey: .freed) ?? 0
        fromPackageCache = try c.decodeIfPresent(Bool.self, forKey: .fromPackageCache)
        notSized = try c.decodeIfPresent(Bool.self, forKey: .notSized)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(relativePath, forKey: .relativePath)
        try c.encode(kind, forKey: .kind)
        if allocated != 0 { try c.encode(allocated, forKey: .allocated) }
        if freed != 0 { try c.encode(freed, forKey: .freed) }
        try c.encodeIfPresent(fromPackageCache, forKey: .fromPackageCache)
        try c.encodeIfPresent(notSized, forKey: .notSized)
    }
}
