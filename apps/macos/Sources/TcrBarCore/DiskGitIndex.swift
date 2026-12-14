import Foundation

/// What a checkout's git index says about it, read without running `git`.
///
/// The Disk tab never walks tracked source (Gil, 2026-12-14: "walk only the
/// changed"). A row's source size is the sum of the index's per-file sizes:
/// logical bytes of tracked files, an estimate, and labelled as one. The
/// index also names what IS walked: every top-level entry it does not list
/// (untracked, so build output or leftovers), and the build directories
/// beside each manifest it lists (`apps/macos/Package.swift` puts
/// `apps/macos/.build` on the list).
public struct GitIndexSummary: Codable, Equatable, Sendable {
    public var indexPath: String
    public var indexModified: Date
    public var entries: Int
    /// Sum of the size field over tracked files (logical, 32-bit per file as git stores it).
    public var trackedBytes: Int64
    /// First path component of every tracked path.
    public var topLevel: Set<String>
    /// Directories, relative to the checkout, holding `Cargo.toml`,
    /// `Package.swift` or `package.json`; `""` is the checkout itself.
    public var manifestDirectories: Set<String>

    static let manifests: Set<String> = ["Cargo.toml", "Package.swift", "package.json"]
}

public enum GitIndexError: Error, Equatable {
    case notACheckout(String)
    case unreadable(String)
    case malformed(String)
}

public enum GitIndexReader {
    /// The index file for a checkout or a linked worktree. A worktree's
    /// `.git` is a file, `gitdir: <main>/.git/worktrees/<name>`, and its
    /// index is in that directory.
    public static func indexPath(checkout: String) throws -> String {
        let dotGit = checkout + "/.git"
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory) else {
            throw GitIndexError.notACheckout(checkout)
        }
        if isDirectory.boolValue { return dotGit + "/index" }
        guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
            let line = text.split(separator: "\n").first, line.hasPrefix("gitdir: ")
        else { throw GitIndexError.notACheckout(checkout) }
        let gitdir = String(line.dropFirst("gitdir: ".count))
        let absolute = gitdir.hasPrefix("/") ? gitdir : checkout + "/" + gitdir
        return BulkWalk.normalize(absolute) + "/index"
    }

    /// Reads the index unless `previous` was read from the same file at the
    /// same mtime, in which case it is returned as is: one `stat`.
    public static func read(checkout: String, previous: GitIndexSummary? = nil) throws -> GitIndexSummary {
        let path = try indexPath(checkout: checkout)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let modified = attributes[.modificationDate] as? Date
        else { throw GitIndexError.unreadable(path) }
        if let previous, previous.indexPath == path, previous.indexModified == modified { return previous }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else {
            throw GitIndexError.unreadable(path)
        }
        // SHA-1 repositories first; a SHA-256 one fails the sanity checks and is re-read.
        for hashLength in [20, 32] {
            if var summary = parse(data, hashLength: hashLength) {
                summary.indexPath = path
                summary.indexModified = modified
                return summary
            }
        }
        throw GitIndexError.malformed(path)
    }

    /// The index format (gitformat-index): a `DIRC` header, then entries of
    /// 40 bytes of stat data (size at offset 36), the object hash, 16 bits of
    /// flags, a second 16 bits in v3+ when the extended bit is set, and the
    /// path: NUL-padded to 8 bytes in v2/v3, prefix-compressed in v4.
    static func parse(_ data: Data, hashLength: Int) -> GitIndexSummary? {
        data.withUnsafeBytes { raw -> GitIndexSummary? in
            func u32(_ at: Int) -> UInt32 {
                UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
            }
            func u16(_ at: Int) -> UInt16 {
                UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt16.self))
            }
            guard raw.count >= 12, u32(0) == 0x4449_5243 else { return nil }
            let version = u32(4)
            guard (2...4).contains(version) else { return nil }
            let count = Int(u32(8))
            var summary = GitIndexSummary(
                indexPath: "", indexModified: .distantPast, entries: count, trackedBytes: 0, topLevel: [],
                manifestDirectories: [])
            var offset = 12
            var previous: [UInt8] = []
            for _ in 0..<count {
                let fixed = 40 + hashLength + 2
                guard offset + fixed <= raw.count else { return nil }
                let start = offset
                let mode = u32(offset + 24)
                let size = u32(offset + 36)
                let flags = u16(offset + 40 + hashLength)
                offset += fixed
                if version >= 3, flags & 0x4000 != 0 { offset += 2 }
                var name: [UInt8]
                if version == 4 {
                    // git's `decode_varint`: each continuation adds one before shifting.
                    guard offset < raw.count else { return nil }
                    var byte = raw[offset]
                    offset += 1
                    var strip = Int(byte & 0x7f)
                    while byte & 0x80 != 0 {
                        guard offset < raw.count, strip < 1 << 24 else { return nil }
                        byte = raw[offset]
                        offset += 1
                        strip = ((strip + 1) << 7) + Int(byte & 0x7f)
                    }
                    guard strip <= previous.count else { return nil }
                    name = Array(previous.prefix(previous.count - strip))
                    while offset < raw.count, raw[offset] != 0 {
                        name.append(raw[offset])
                        offset += 1
                    }
                    offset += 1
                } else {
                    let length = Int(flags & 0x0fff)
                    guard length < 0x0fff else { return nil }
                    guard offset + length <= raw.count else { return nil }
                    name = Array(raw[offset..<(offset + length)])
                    // NUL-padded so the whole entry is a multiple of 8 bytes.
                    offset = start + ((offset + length - start) / 8 + 1) * 8
                }
                guard !name.isEmpty, name.first != UInt8(ascii: "/") else { return nil }
                previous = name
                let objectType = mode >> 12
                // 0o10 regular file, 0o12 symlink; a gitlink (0o16) or a sparse
                // directory entry (0o04) has no size of its own here.
                if objectType == 0o10 || objectType == 0o12 { summary.trackedBytes += Int64(size) }
                let path = String(decoding: name, as: UTF8.self)
                let parts = path.split(separator: "/", maxSplits: Int.max, omittingEmptySubsequences: false)
                summary.topLevel.insert(String(parts[0]))
                if let last = parts.last, GitIndexSummary.manifests.contains(String(last)) {
                    summary.manifestDirectories.insert(parts.dropLast().joined(separator: "/"))
                }
            }
            return offset <= raw.count ? summary : nil
        }
    }
}
