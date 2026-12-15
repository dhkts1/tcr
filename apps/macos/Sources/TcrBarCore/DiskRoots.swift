import Darwin
import Foundation

/// One directory whose entries become rows.
public struct DiskRoot: Codable, Hashable, Sendable {
    public var kind: DiskRootKind
    /// Canonical path, as FSEvents reports it (`/private/var/...`, not `/var/...`).
    public var path: String
    /// The root itself is one row (a `CARGO_TARGET_DIR`), not its entries.
    public var isItself: Bool
    /// Known leftovers: the entries each pattern matches are one row together.
    public var patterns: [DiskLeftoverPattern]

    public init(
        kind: DiskRootKind, path: String, isItself: Bool = false, patterns: [DiskLeftoverPattern] = []
    ) {
        self.kind = kind
        self.path = path
        self.isItself = isItself
        self.patterns = patterns
    }
}

/// A known kind of leftover, by name: every top-level entry of a root that
/// matches is one row. Adding a kind of leftover is a row in a table here,
/// not code.
public struct DiskLeftoverPattern: Codable, Hashable, Sendable {
    public var label: String
    public var prefix: String
    public var suffix: String
    /// The entry is a heap whose children are the members (`*.code_sign_clone`,
    /// where each child is one launch copy of the app).
    public var membersAreChildren: Bool

    public init(label: String, prefix: String = "", suffix: String = "", membersAreChildren: Bool = false) {
        self.label = label
        self.prefix = prefix
        self.suffix = suffix
        self.membersAreChildren = membersAreChildren
    }

    public func matches(_ name: String) -> Bool {
        name.count > prefix.count + suffix.count && name.hasPrefix(prefix) && name.hasSuffix(suffix)
    }

    /// The per-user temp folder `T/`, where a killed browser or test run
    /// leaves its profiles. First match wins, so the launch-copy heap is ahead
    /// of the Chrome profile prefix it also matches. Only `T/`: in `C/` the
    /// same prefix names Chrome's live helper caches (`com.google.Chrome.helper`).
    public static let temp: [DiskLeftoverPattern] = [
        .init(label: "Chrome launch copies", suffix: ".code_sign_clone", membersAreChildren: true),
        .init(label: "Chrome temp profiles", prefix: "com.google.Chrome."),
        .init(label: "Chromedriver profiles", prefix: "scoped_dir"),
        .init(label: "Playwright profiles", prefix: "playwright_"),
        .init(label: "Playwright artifacts", prefix: "playwright-artifacts-"),
        .init(label: "Playwright transform cache", prefix: "playwright-transform-cache-"),
        .init(label: "Puppeteer profiles", prefix: "puppeteer_dev_"),
    ]

    /// `X/`: the heap of Chrome launch copies, one child per launch.
    public static let launchCopies: [DiskLeftoverPattern] = [temp[0]]

    /// `~/.agent-browser`: one folder per browser session. `auth/` (saved
    /// logins) matches nothing and is never part of a leftover row.
    public static let agentBrowser: [DiskLeftoverPattern] = [
        .init(label: "agent-browser sessions", suffix: ".target")
    ]
}

/// Where the Disk tab looks, and how a root's entries become rows.
///
/// Rows are few on purpose (Gil, 2026-12-15: "do smart, no need to go into
/// huge folders"): a checkout is a row, each known leftover pattern is a row,
/// and everything else in a root is ONE row, "other", sized together. An
/// entry of "other" at or above the size floor is lifted out as its own row
/// when "other" is sized (``DiskScanner``).
public struct DiskRoots: Sendable {
    public var roots: [DiskRoot] {
        didSet { setMatchOrder() }
    }
    /// The roots longest path first, each with its path's bytes: what
    /// ``rowPath(for:)`` compares, made once per change of `roots`.
    private var matchOrder: [DiskRoot] = []
    /// Every root path's bytes end to end, and each one's place in it: plain
    /// values, so a compare retains nothing.
    private var matchBlob: [UInt8] = []
    private var matchSpans: [(start: Int, count: Int, isItself: Bool)] = []

    private mutating func setMatchOrder() {
        matchOrder = roots.sorted { $0.path.utf8.count > $1.path.utf8.count }
        matchBlob = []
        matchSpans = []
        for root in matchOrder {
            matchSpans.append((matchBlob.count, root.path.utf8.count, root.isItself))
            matchBlob += root.path.utf8
        }
    }

    /// The name of a root's row for everything not otherwise a row.
    public static let restName = "other"

    /// Roots taken as given, not resolved on this disk: the render harness's fixtures.
    public static func pinned(_ roots: [DiskRoot]) -> DiskRoots {
        var out = DiskRoots(roots: [])
        out.roots = roots
        return out
    }

    public init(roots: [DiskRoot]) {
        self.roots = roots.compactMap { root in
            DiskRoots.canonical(root.path).map {
                DiskRoot(kind: root.kind, path: $0, isItself: root.isItself, patterns: root.patterns)
            }
        }
        // `didSet` does not run in an initializer.
        setMatchOrder()
    }

    /// This Mac's roots: worktrees, checkouts, `CARGO_TARGET_DIR`, the cache
    /// folders, `~/.agent-browser`, and the per-user temp folders `T/`, `X/`
    /// and `C/` where a killed browser leaves its launch copies.
    public static func standard(home: String, environment: [String: String]) -> DiskRoots {
        var roots = [
            DiskRoot(kind: .worktrees, path: home + "/worktrees"),
            DiskRoot(kind: .checkouts, path: home + "/personal"),
            DiskRoot(kind: .checkouts, path: home + "/git"),
            DiskRoot(kind: .caches, path: home + "/Library/Caches"),
            DiskRoot(kind: .caches, path: home + "/.cache"),
            DiskRoot(kind: .caches, path: home + "/.agent-browser"),
        ]
        if let target = environment["CARGO_TARGET_DIR"], !target.isEmpty {
            roots.append(DiskRoot(kind: .targets, path: target, isItself: true))
        }
        if let temp = userDirectory(_CS_DARWIN_USER_TEMP_DIR) {
            let base = (temp as NSString).deletingLastPathComponent
            for name in ["T", "X", "C"] { roots.append(DiskRoot(kind: .caches, path: base + "/" + name)) }
        }
        return DiskRoots(roots: roots.map { withPatterns($0, home: home) })
    }

    /// A root with the leftover patterns its path is known for, and none for
    /// any other path: only the system temp folders `T/` (profiles) and `X/`
    /// (launch copies), and `~/.agent-browser` (sessions), whatever was
    /// stored or picked. A folder a person adds to watch its size (say
    /// `~/Downloads`) gets no patterns, so nothing in it is ever a leftover.
    public static func withPatterns(_ root: DiskRoot, home: String) -> DiskRoot {
        var out = root
        out.patterns = []
        let path = canonical(root.path) ?? root.path
        if path == (canonical(home + "/.agent-browser") ?? home + "/.agent-browser") {
            out.patterns = DiskLeftoverPattern.agentBrowser
        } else if let temp = userDirectory(_CS_DARWIN_USER_TEMP_DIR),
            let base = canonical((temp as NSString).deletingLastPathComponent)
        {
            if path == base + "/T" { out.patterns = DiskLeftoverPattern.temp }
            if path == base + "/X" { out.patterns = DiskLeftoverPattern.launchCopies }
        }
        return out
    }

    static func userDirectory(_ name: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(name, &buffer, buffer.count) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Whether a row is a root's "other" row.
    public func isRest(_ ref: DiskItemRef) -> Bool {
        roots.contains { !$0.isItself && $0.path == ref.path }
    }

    /// Every row, cheaply: one `readdir` per root, a `stat` or two per entry,
    /// nothing sized. In a worktree or checkout root a folder holding `.git`
    /// is a row and a symlink is listed as a link to its target, never sized;
    /// an entry matching one of the root's patterns joins that pattern's row;
    /// anything else makes the root's "other" row. An entry that is itself
    /// another root is skipped.
    public func list() -> [DiskItem] {
        let rootPaths = Set(roots.map(\.path))
        var out: [DiskItem] = []
        for root in roots {
            if root.isItself {
                let name = (root.path as NSString).pathComponents.suffix(2).joined(separator: "/")
                out.append(
                    DiskItem(
                        ref: .init(path: root.path, kind: root.kind, name: name),
                        touched: Self.touched(root.path)))
                continue
            }
            guard let entries = Self.entries(root.path) else {
                continue
            }
            let holdsCheckouts = root.kind == .checkouts || root.kind == .worktrees
            var groups: [Int: [String]] = [:]
            var rest = false
            for (name, type) in entries.sorted(by: { $0.name < $1.name }) where name != ".DS_Store" {
                let path = root.path + "/" + name
                if rootPaths.contains(path) { continue }
                if holdsCheckouts, type == S_IFLNK {
                    // `~/git/x` -> `~/personal/x`: visible, never sized twice.
                    out.append(
                        DiskItem(
                            ref: .init(
                                path: path, kind: root.kind, name: name,
                                linkTarget: Self.canonical(path) ?? "?"),
                            touched: .distantPast))
                } else if holdsCheckouts, type == S_IFDIR, Self.exists(path + "/.git") {
                    out.append(
                        DiskItem(
                            ref: .init(path: path, kind: root.kind, name: name), touched: Self.touched(path)))
                } else if type == S_IFDIR, let index = root.patterns.firstIndex(where: { $0.matches(name) }) {
                    groups[index, default: []].append(path)
                } else {
                    rest = true
                }
            }
            for (index, paths) in groups.sorted(by: { $0.key < $1.key }) {
                out.append(Self.row(pattern: root.patterns[index], paths: paths, kind: root.kind))
            }
            if rest {
                out.append(
                    DiskItem(
                        ref: .init(path: root.path, kind: root.kind, name: Self.restName),
                        touched: Self.touched(root.path)))
            }
        }
        return out
    }

    /// A pattern's row: its entries, or for a heap of launch copies
    /// (`*.code_sign_clone/*`) the heap's children, as members.
    static func row(pattern: DiskLeftoverPattern, paths: [String], kind: DiskRootKind) -> DiskItem {
        var members = paths
        if pattern.membersAreChildren {
            members = paths.flatMap { heap in
                ((try? FileManager.default.contentsOfDirectory(atPath: heap)) ?? []).sorted().map {
                    heap + "/" + $0
                }
            }
        }
        // One `lstat` per member: a leftover has no git index to look at.
        let touched = paths.map(Self.modified).max() ?? .distantPast
        return DiskItem(
            ref: .init(path: paths[0], kind: kind, name: pattern.label, members: members), touched: touched)
    }

    /// The newer of the entry's own mtime and its git index's.
    static func touched(_ path: String) -> Date {
        var newest = Date.distantPast
        for candidate in [path, path + "/.git/index", path + "/.git"] {
            var st = stat()
            if lstat(candidate, &st) == 0 {
                newest = max(newest, Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)))
            }
        }
        return newest
    }

    /// The row a changed path belongs to, by prefix: the root, then the
    /// path's first component under it. `nil` for a path outside every root.
    ///
    /// Called for every live event, thousands a second under a busy
    /// `~/worktrees`: it compares bytes against ``matchOrder`` (the roots,
    /// longest first, sorted once when they are set) and builds a string only
    /// for its answer. Sorting the roots by `String.count` on every call cost
    /// a third of a core on a live Mac (2026-12-15).
    public func rowPath(for path: String) -> (root: DiskRoot, row: String)? {
        rowSlice(for: path).map { (matchOrder[$0.root], String($0.row)) }
    }

    /// ``rowPath(for:)`` without building a string: the root's index in
    /// ``matchOrder`` and the row's path as a slice of `path`. The live
    /// stream's hot path, where most events fall in a row already noted.
    func rowSlice(for path: String) -> (root: Int, row: Substring)? {
        var path = path
        guard let (index, end) = path.withUTF8({ match($0) }) else { return nil }
        guard let end else { return (index, Substring(matchOrder[index].path)) }
        // `end` falls on a "/", so the index is a character boundary.
        return (index, path[..<path.utf8.index(path.utf8.startIndex, offsetBy: end)])
    }

    /// Which root (an index into ``matchOrder``) holds the path, and where its
    /// row's path ends (`nil`: the row is the root itself). Concrete over a
    /// buffer, so even an unoptimized build compares bytes in a plain loop.
    private func match(_ bytes: UnsafeBufferPointer<UInt8>) -> (Int, Int?)? {
        let slash = UInt8(ascii: "/")
        let count = bytes.count
        guard let base = bytes.baseAddress else { return nil }
        return matchBlob.withUnsafeBufferPointer { blob -> (Int, Int?)? in
            guard let blobBase = blob.baseAddress else { return nil }
            for index in 0..<matchSpans.count {
                let span = matchSpans[index]
                let n = span.count
                guard count >= n else { continue }
                if count > n, base[n] != slash { continue }
                guard memcmp(base, blobBase + span.start, n) == 0 else { continue }
                if count == n || span.isItself { return (index, nil) }
                var end = n + 1
                while end < count, base[end] != slash { end += 1 }
                return (index, end)
            }
            return nil
        }
    }
}

extension DiskRoots {
    /// One entry's own mtime, one `lstat`.
    static func modified(_ path: String) -> Date {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .distantPast }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }
}

extension DiskRoots {
    /// A folder's entries with their types, from `readdir` alone: its
    /// `d_type` says folder or link, so a root of thousands of entries (the
    /// temp folder held 6,400) costs no `lstat` per entry. An entry whose type
    /// the volume does not report is `lstat`ed.
    static func entries(_ path: String) -> [(name: String, type: mode_t)]? {
        guard let directory = opendir(path) else { return nil }
        defer { closedir(directory) }
        var out: [(name: String, type: mode_t)] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != ".", name != ".." else { continue }
            switch Int32(entry.pointee.d_type) {
            case DT_DIR: out.append((name, S_IFDIR))
            case DT_LNK: out.append((name, S_IFLNK))
            case DT_UNKNOWN:
                var st = stat()
                guard lstat(path + "/" + name, &st) == 0 else { continue }
                out.append((name, st.st_mode & S_IFMT))
            default: out.append((name, S_IFREG))
            }
        }
        return out
    }

    static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }
}
