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
        self.linkTarget = linkTarget
    }

    /// Every directory the row stands for.
    public var paths: [String] { members.isEmpty ? [path] : members }
}

/// A row: identity, a cheap "touched" read taken at listing, and its measured
/// size once its walk finished.
public struct DiskItem: Codable, Equatable, Identifiable, Sendable {
    public var ref: DiskItemRef
    /// The directory's own mtime or its git index's, whichever is newer: two
    /// `stat`s at listing, so the first scan can order before any size is known.
    public var touchedHint: Date
    /// The walked parts combined: build output, untracked entries, a cache.
    /// Never tracked source, which is ``sourceEstimate``.
    public var usage: DiskUsage?
    public var measuredAt: Date?
    /// Tracked files' logical size from the git index: an estimate, labelled
    /// as one, never walked. `nil` for a row with no index.
    public var sourceEstimate: Int64?
    /// Parts planned but not measured yet: the row shows a skeleton while > 0.
    public var pendingParts = 0

    public init(ref: DiskItemRef, touchedHint: Date, usage: DiskUsage? = nil, measuredAt: Date? = nil) {
        self.ref = ref
        self.touchedHint = touchedHint
        self.usage = usage
        self.measuredAt = measuredAt
    }

    /// The size column: walked bytes plus the source estimate.
    public var displaySize: Int64 { (usage?.allocated ?? 0) + (sourceEstimate ?? 0) }

    public var id: String { ref.path }

    /// The "touched" column: the row's own mtime or its index's, whichever is
    /// newer. Source is never walked, so this is what a git operation or a new
    /// top-level entry leaves behind.
    public var touched: Date { touchedHint }
}
