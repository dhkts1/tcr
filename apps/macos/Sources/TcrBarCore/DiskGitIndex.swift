import Foundation

/// What a checkout's git index says about it, read without running `git`.
///
/// The Disk tab never walks tracked source (Gil, 2026-12-14: "walk only the
/// changed"). The sum of the index's per-file sizes (logical bytes of tracked
/// files, an estimate) stands for tracked source in a row's size and is its
/// "source" line. The index also names where build and dependency folders
/// can sit: beside a manifest it tracks, at any depth (`apps/macos/.build`
/// beside `Package.swift`, `tools/x/.venv` beside `pyproject.toml`).
public struct GitIndexSummary: Codable, Equatable, Sendable {
    public var indexPath: String
    public var indexModified: Date
    public var entries: Int
    /// Sum of the size field over tracked files (logical, 32-bit per file as git stores it).
    public var trackedBytes: Int64
    /// First path component of every tracked path.
    public var topLevel: Set<String>
    /// Directories, relative to the checkout, holding a manifest a build or
    /// dependency folder sits beside (``manifests``); `""` is the checkout
    /// itself.
    public var manifestDirectories: Set<String>

    /// `target/` beside `Cargo.toml`, `.build/` beside `Package.swift`,
    /// `node_modules/` and `.next/` beside `package.json`, `.venv/` beside a
    /// Python project's files, at any depth. Checking only these folders, not
    /// every tracked one, keeps a large checkout to a few dozen `lstat`s.
    static let manifests: [[UInt8]] =
        [
            "Cargo.toml", "Package.swift", "package.json", "pyproject.toml", "requirements.txt", "uv.lock",
            "setup.py", "Pipfile", "poetry.lock",
        ].map { Array($0.utf8) }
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
            // One buffer for every entry's path: v4 strips and appends to the
            // previous path, v2/v3 refill it; no allocation per entry.
            var name: [UInt8] = []
            name.reserveCapacity(4096)
            var previousTop: [UInt8] = []
            for _ in 0..<count {
                let fixed = 40 + hashLength + 2
                guard offset + fixed <= raw.count else { return nil }
                let start = offset
                let mode = u32(offset + 24)
                let size = u32(offset + 36)
                let flags = u16(offset + 40 + hashLength)
                offset += fixed
                if version >= 3, flags & 0x4000 != 0 { offset += 2 }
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
                    guard strip <= name.count else { return nil }
                    name.removeLast(strip)
                    while offset < raw.count, raw[offset] != 0 {
                        name.append(raw[offset])
                        offset += 1
                    }
                    offset += 1
                } else {
                    let length = Int(flags & 0x0fff)
                    guard length < 0x0fff else { return nil }
                    guard offset + length <= raw.count else { return nil }
                    name.removeAll(keepingCapacity: true)
                    name.append(contentsOf: raw[offset..<(offset + length)])
                    // NUL-padded so the whole entry is a multiple of 8 bytes.
                    offset = start + ((offset + length - start) / 8 + 1) * 8
                }
                guard !name.isEmpty, name.first != UInt8(ascii: "/") else { return nil }
                let objectType = mode >> 12
                // 0o10 regular file, 0o12 symlink; a gitlink (0o16) or a sparse
                // directory entry (0o04) has no size of its own here.
                if objectType == 0o10 || objectType == 0o12 { summary.trackedBytes += Int64(size) }
                // Bytes, not strings: an index holds 100,000 entries, sorted,
                // so a top-level name repeats and becomes a string once.
                let slash = UInt8(ascii: "/")
                let firstSlash = name.firstIndex(of: slash) ?? name.endIndex
                if !previousTop.elementsEqual(name[..<firstSlash]) {
                    previousTop = Array(name[..<firstSlash])
                    summary.topLevel.insert(String(decoding: previousTop, as: UTF8.self))
                }
                let lastSlash = name.lastIndex(of: slash)
                let leafStart = lastSlash.map { $0 + 1 } ?? 0
                let leaf = name[leafStart...]
                if GitIndexSummary.manifests.contains(where: {
                    $0.count == leaf.count && $0.elementsEqual(leaf)
                }) {
                    summary.manifestDirectories.insert(
                        lastSlash.map { String(decoding: name[..<$0], as: UTF8.self) } ?? "")
                }
            }
            return offset <= raw.count ? summary : nil
        }
    }
}
