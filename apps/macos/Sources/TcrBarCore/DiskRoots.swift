import Darwin
import Foundation

/// One directory whose entries become rows.
public struct DiskRoot: Codable, Hashable, Sendable {
    public var kind: DiskRootKind
    /// Canonical path, as FSEvents reports it (`/private/var/...`, not `/var/...`).
    public var path: String
    /// The root itself is one row (a `CARGO_TARGET_DIR`), not its entries.
    public var isItself: Bool
    /// Look-alike entries (`playwright_chromiumdev_profile-AbC123`, ...)
    /// fold into one row (``DiskRoots/groupKey(_:)``).
    public var groupsLookAlikes: Bool

    public init(kind: DiskRootKind, path: String, isItself: Bool = false, groupsLookAlikes: Bool = false) {
        self.kind = kind
        self.path = path
        self.isItself = isItself
        self.groupsLookAlikes = groupsLookAlikes
    }
}

/// Where the Disk tab looks, and how a root's entries become rows.
public struct DiskRoots: Sendable {
    public var roots: [DiskRoot]

    public init(roots: [DiskRoot]) {
        self.roots = roots.compactMap { root in
            DiskRoots.canonical(root.path).map {
                DiskRoot(
                    kind: root.kind, path: $0, isItself: root.isItself,
                    groupsLookAlikes: root.groupsLookAlikes)
            }
        }
    }

    /// This Mac's roots: worktrees, checkouts, `CARGO_TARGET_DIR`, the cache
    /// folders, `~/.agent-browser`, and the per-user temp folders `T/`, `X/`
    /// and `C/` where a killed browser leaves its launch copies.
    public static func standard(home: String, environment: [String: String]) -> DiskRoots {
        var roots = [
            DiskRoot(kind: .worktrees, path: home + "/worktrees"),
            DiskRoot(kind: .checkouts, path: home + "/personal"),
            DiskRoot(kind: .checkouts, path: home + "/git"),
            DiskRoot(kind: .caches, path: home + "/Library/Caches", groupsLookAlikes: true),
            DiskRoot(kind: .caches, path: home + "/.cache", groupsLookAlikes: true),
            DiskRoot(kind: .caches, path: home + "/.agent-browser", groupsLookAlikes: true),
        ]
        if let target = environment["CARGO_TARGET_DIR"], !target.isEmpty {
            roots.append(DiskRoot(kind: .targets, path: target, isItself: true))
        }
        if let temp = userDirectory(_CS_DARWIN_USER_TEMP_DIR) {
            let base = (temp as NSString).deletingLastPathComponent
            for name in ["T", "X", "C"] {
                roots.append(DiskRoot(kind: .caches, path: base + "/" + name, groupsLookAlikes: true))
            }
        }
        return DiskRoots(roots: roots)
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

    /// Every row, cheaply: one `readdir` per root, a `stat` or two per entry,
    /// nothing walked. A symlink entry is listed as a link to its target and
    /// never measured; an entry that is itself another root is skipped.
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
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
                continue
            }
            var groups: [String: [String]] = [:]
            for name in names.sorted() where name != ".DS_Store" {
                let path = root.path + "/" + name
                if rootPaths.contains(path) { continue }
                var st = stat()
                guard lstat(path, &st) == 0 else { continue }
                if st.st_mode & S_IFMT == S_IFLNK {
                    // `~/git/x` -> `~/personal/x`: visible, never sized twice.
                    guard root.kind == .checkouts || root.kind == .worktrees else { continue }
                    let target = Self.canonical(path)
                    out.append(
                        DiskItem(
                            ref: .init(path: path, kind: root.kind, name: name, linkTarget: target ?? "?"),
                            touched: .distantPast))
                    continue
                }
                guard st.st_mode & S_IFMT == S_IFDIR else { continue }
                if root.groupsLookAlikes {
                    groups[Self.groupKey(name), default: []].append(path)
                } else {
                    out.append(
                        DiskItem(
                            ref: .init(path: path, kind: root.kind, name: name),
                            touched: Self.touched(path)))
                }
            }
            for (key, paths) in groups.sorted(by: { $0.key < $1.key }) {
                out.append(Self.row(key: key, paths: paths, kind: root.kind))
            }
        }
        return out
    }

    /// A cache root's row: one entry, a group of look-alikes, or a folder that
    /// is itself a heap of launch copies (`*.code_sign_clone/*`), whose
    /// children are the members.
    static func row(key: String, paths: [String], kind: DiskRootKind) -> DiskItem {
        let first = paths[0]
        let name = (first as NSString).lastPathComponent
        var members = paths.count > 1 ? paths : []
        if paths.count == 1, name.hasSuffix(".code_sign_clone"),
            let children = try? FileManager.default.contentsOfDirectory(atPath: first)
        {
            members = children.sorted().map { first + "/" + $0 }
        }
        let display = paths.count > 1 ? Self.displayName(key) : name
        let touched = paths.map(Self.touched).max() ?? .distantPast
        return DiskItem(
            ref: .init(path: first, kind: kind, name: display, members: members), touched: touched)
    }

    /// The name with its random part folded: every digit run becomes `#`,
    /// and a trailing token that looks generated (mixed case, or letters and
    /// digits, six or more characters, after `-`, `_` or `.`) becomes `*`.
    /// `scoped_dir12345_678` -> `scoped_dir#_#`, `code_sign_clone.aB3xYz` ->
    /// `code_sign_clone.*`, `com.google.Chrome.code_sign_clone` unchanged.
    public static func groupKey(_ name: String) -> String {
        var base = name
        if let cut = base.lastIndex(where: { "-_.".contains($0) }) {
            let token = base[base.index(after: cut)...]
            let hasLetter = token.contains(where: \.isLetter)
            let hasDigit = token.contains(where: \.isNumber)
            // Letters alone are generated only when the case flips on at least half
            // the characters (`aBcDeF`); a CamelCase word (`AMPLibraryAgent`) is a
            // name, and folding it once grouped every `com.apple.*` cache as one row.
            let letters = token.filter(\.isLetter)
            let flips = zip(letters, letters.dropFirst()).filter { $0.isUppercase != $1.isUppercase }.count
            if token.count >= 6, token.allSatisfy({ $0.isLetter || $0.isNumber }),
                (hasDigit && hasLetter) || flips * 2 >= token.count
            {
                base = String(base[...cut]) + "*"
            }
        }
        var out = ""
        var inDigits = false
        for character in base {
            if character.isNumber {
                if !inDigits { out.append("#") }
                inDigits = true
            } else {
                out.append(character)
                inDigits = false
            }
        }
        return out
    }

    /// `playwright_chromiumdev_profile-*` -> `playwright_chromiumdev_profile-…`.
    static func displayName(_ key: String) -> String {
        key.replacingOccurrences(of: "*", with: "…").replacingOccurrences(of: "#", with: "…")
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
    public func rowPath(for path: String) -> (root: DiskRoot, row: String)? {
        for root in roots.sorted(by: { $0.path.count > $1.path.count }) {
            if path == root.path { return (root, root.path) }
            guard path.hasPrefix(root.path + "/") else { continue }
            if root.isItself { return (root, root.path) }
            let rest = path.dropFirst(root.path.count + 1)
            let first = rest.split(separator: "/", maxSplits: 1).first.map(String.init) ?? String(rest)
            return (root, root.path + "/" + first)
        }
        return nil
    }
}
