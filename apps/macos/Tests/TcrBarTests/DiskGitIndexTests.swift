import XCTest

@testable import TcrBarCore

/// The index reader against indexes `git` itself wrote, in temp repos: v2 (the
/// default), v4 (prefix-compressed paths), and a linked worktree whose index
/// lives under the main checkout's `.git/worktrees/`.
final class DiskGitIndexTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-index-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(DiskSizerTests.realpath(base.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Files whose sizes sum to a known figure, over nested paths with shared
    /// prefixes (what v4 compresses), plus manifests at two depths.
    private func makeRepo(_ name: String) throws -> (path: String, bytes: Int64) {
        let repo = root + "/" + name
        let files: [(String, Int)] = [
            ("README.md", 100), ("Cargo.toml", 40), ("src/main.rs", 2_000), ("src/lib.rs", 3_000),
            ("src/deep/nested/module.rs", 12_345), ("apps/macos/Package.swift", 300),
            ("apps/macos/Sources/App/main.swift", 777), ("web/package.json", 50),
        ]
        for (path, size) in files {
            let full = repo + "/" + path
            try FileManager.default.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(repeating: 65, count: size).write(to: URL(fileURLWithPath: full))
        }
        try git(repo, "init", "-q", "-b", "main")
        try git(repo, "add", "-A")
        try git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init")
        return (repo, Int64(files.reduce(0) { $0 + $1.1 }))
    }

    func testAVersionTwoIndexSumsTrackedSizesAndNamesTopLevelAndEveryFolder() throws {
        let (repo, bytes) = try makeRepo("v2")
        let summary = try GitIndexReader.read(checkout: repo)
        XCTAssertEqual(summary.entries, 8)
        XCTAssertEqual(summary.trackedBytes, bytes)
        XCTAssertEqual(summary.topLevel, ["README.md", "Cargo.toml", "src", "apps", "web"])
        XCTAssertEqual(
            summary.directories,
            [
                "", "src", "src/deep", "src/deep/nested", "apps", "apps/macos", "apps/macos/Sources",
                "apps/macos/Sources/App", "web",
            ])
    }

    /// A path of over 128 bytes followed by a short one makes the second
    /// entry strip more than 127 bytes, so its varint needs a continuation
    /// byte: the case a one-byte fixture never reaches.
    func testAVersionFourIndexWithCompressedPathsReadsTheSame() throws {
        var (repo, bytes) = try makeRepo("v4")
        let long = "apps/" + String(repeating: "deep-folder-name/", count: 10) + "file.rs"
        try FileManager.default.createDirectory(
            atPath: repo + "/" + (long as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try Data(repeating: 67, count: 999).write(to: URL(fileURLWithPath: repo + "/" + long))
        bytes += 999
        try git(repo, "add", "-A")
        try git(repo, "update-index", "--index-version", "4")
        let data = try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index"))
        XCTAssertEqual(data[7], 4, "the fixture is not a v4 index")
        let summary = try GitIndexReader.read(checkout: repo)
        XCTAssertEqual(summary.trackedBytes, bytes)
        XCTAssertTrue(
            summary.directories.isSuperset(of: ["src/deep/nested", "apps/macos/Sources/App", "web"]))
        XCTAssertTrue(summary.directories.contains((long as NSString).deletingLastPathComponent))
        XCTAssertTrue(summary.topLevel.contains("src"))
    }

    func testALinkedWorktreesIndexIsFoundThroughItsGitFile() throws {
        let (repo, bytes) = try makeRepo("main")
        let worktree = root + "/wt"
        try git(repo, "worktree", "add", "-q", "-b", "feature", worktree)
        let path = try GitIndexReader.indexPath(checkout: worktree)
        XCTAssertTrue(path.hasPrefix(repo + "/.git/worktrees/"), path)
        XCTAssertEqual(try GitIndexReader.read(checkout: worktree).trackedBytes, bytes)
    }

    /// Unchanged mtime: the previous summary comes back without a read.
    func testAnUnchangedIndexIsNotReadAgain() throws {
        let (repo, _) = try makeRepo("cached")
        var first = try GitIndexReader.read(checkout: repo)
        first.trackedBytes = -1  // a marker only the cache path would return
        XCTAssertEqual(try GitIndexReader.read(checkout: repo, previous: first).trackedBytes, -1)
        try Data(repeating: 66, count: 10).write(to: URL(fileURLWithPath: repo + "/new.txt"))
        try git(repo, "add", "new.txt")
        XCTAssertGreaterThan(try GitIndexReader.read(checkout: repo, previous: first).trackedBytes, 0)
    }

    func testAFolderThatIsNotACheckoutThrows() throws {
        try FileManager.default.createDirectory(atPath: root + "/plain", withIntermediateDirectories: true)
        XCTAssertThrowsError(try GitIndexReader.read(checkout: root + "/plain"))
    }

    func testGarbageIsMalformedNotACrash() {
        XCTAssertNil(GitIndexReader.parse(Data("DIRC\0\0\0\u{2}\0\0\0\u{5}short".utf8), hashLength: 20))
        XCTAssertNil(GitIndexReader.parse(Data("NOPE".utf8), hashLength: 20))
    }

    private func git(_ repo: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo] + arguments
        process.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": root]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments) failed")
    }
}
