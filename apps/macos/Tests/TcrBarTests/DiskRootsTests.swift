import XCTest

@testable import TcrBarCore

final class DiskRootsTests: XCTestCase {
    private var root = ""

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-roots-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(DiskSizerTests.realpath(base.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    func testPatternsMatchTheirLeftoversAndNothingElse() {
        func label(_ name: String) -> String? {
            DiskLeftoverPattern.temp.first { $0.matches(name) }?.label
        }
        XCTAssertEqual(label("playwright_chromiumdev_profile-AbC123"), "Playwright profiles")
        XCTAssertEqual(label("playwright-artifacts-3aF9xQ"), "Playwright artifacts")
        XCTAssertEqual(
            label("com.google.Chrome.code_sign_clone"), "Chrome launch copies", "the heap, not a profile")
        XCTAssertEqual(label("com.google.Chrome.x1Yz2W"), "Chrome temp profiles")
        XCTAssertEqual(label("scoped_dir12345_678"), "Chromedriver profiles")
        XCTAssertEqual(label("puppeteer_dev_chrome_profile-Qq1Ww2"), "Puppeteer profiles")
        XCTAssertNil(label("com.google.Chrome"), "a cache named for the app is not a leftover")
        XCTAssertNil(label("TemporaryDirectory.aBcDeF"))
        XCTAssertNil(label("playwright_"), "a bare prefix matches nothing")
        XCTAssertNil(
            DiskLeftoverPattern.agentBrowser.first { $0.matches("auth") }, "saved logins are never a leftover"
        )
    }

    /// A checkout is a row, a link is a link, each pattern is one row, and
    /// everything else in a root is its one "other" row.
    func testListingMakesCheckoutsLinksPatternsAndOneOtherRowPerRoot() throws {
        let worktrees = try dir("worktrees")
        let personal = try dir("personal")
        let git = try dir("git")
        let caches = try dir("caches")
        _ = try dir("worktrees/feature-a/.git")
        _ = try dir("worktrees/feature-b/.git")
        _ = try dir("worktrees/scratch.target")
        _ = try dir("personal/app/.git")
        try FileManager.default.createSymbolicLink(
            atPath: git + "/app", withDestinationPath: personal + "/app")
        for suffix in ["AbC123", "XyZ789", "Qq1Ww2"] {
            _ = try dir("caches/playwright_chromiumdev_profile-\(suffix)")
        }
        _ = try dir("caches/Homebrew")
        _ = try dir("caches/TemporaryDirectory.aBcDeF")
        for index in 0..<3 {
            _ = try dir("caches/com.example.Thing.code_sign_clone/code_sign_clone.\(index)aBcDeF")
        }
        let roots = DiskRoots(roots: [
            DiskRoot(kind: .worktrees, path: worktrees), DiskRoot(kind: .checkouts, path: personal),
            DiskRoot(kind: .checkouts, path: git),
            DiskRoot(kind: .caches, path: caches, patterns: DiskLeftoverPattern.temp),
        ])
        let listed = roots.list().map(\.ref)
        XCTAssertEqual(
            listed.map(\.name).sorted(),
            [
                "Chrome launch copies", "Playwright profiles", "app", "app", "feature-a", "feature-b",
                "other",
                "other",
            ])
        XCTAssertEqual(
            Set(listed.filter { $0.name == DiskRoots.restName }.map(\.path)), [worktrees, caches],
            "personal and git hold only rows, so they have no other row")
        XCTAssertTrue(listed.filter { $0.name == DiskRoots.restName }.allSatisfy { roots.isRest($0) })
        let link = try XCTUnwrap(listed.first { $0.linkTarget != nil })
        XCTAssertEqual(link.linkTarget, personal + "/app", "a symlinked checkout must say where it points")
        XCTAssertEqual(listed.first { $0.name == "Playwright profiles" }?.members.count, 3)
        XCTAssertEqual(listed.first { $0.name == "Chrome launch copies" }?.members.count, 3)
    }

    func testARootInsideAnotherRootIsNotAlsoARowOfIt() throws {
        let cache = try dir("cache")
        let nested = try dir("cache/target-root")
        let roots = DiskRoots(roots: [
            DiskRoot(kind: .caches, path: cache), DiskRoot(kind: .targets, path: nested, isItself: true),
        ])
        let paths = roots.list().map(\.ref.path)
        XCTAssertEqual(paths.filter { $0 == nested }.count, 1, "the target root was listed twice: \(paths)")
    }

    func testAChangedPathMapsToItsRow() throws {
        let worktrees = try dir("worktrees")
        let roots = DiskRoots(roots: [DiskRoot(kind: .worktrees, path: worktrees)])
        XCTAssertEqual(roots.rowPath(for: worktrees + "/a/target/debug")?.row, worktrees + "/a")
        XCTAssertEqual(roots.rowPath(for: worktrees)?.row, worktrees)
        XCTAssertNil(roots.rowPath(for: root + "/elsewhere"))
    }

    func testTheStandardRootsIncludeTheTempFoldersWhereLaunchCopiesLand() {
        let roots = DiskRoots.standard(home: NSHomeDirectory(), environment: [:]).roots
        let temp = try? XCTUnwrap(DiskRoots.userDirectory(_CS_DARWIN_USER_TEMP_DIR))
        XCTAssertNotNil(temp)
        XCTAssertTrue(
            roots.contains { $0.path.hasSuffix("/T") && $0.kind == .caches }, "\(roots.map(\.path))")
        // Profiles in T/ only: in C/ the Chrome prefix names its live helper
        // caches. X/ holds the launch-copy heap and nothing else.
        let patterns = { (suffix: String) in roots.first { $0.path.hasSuffix(suffix) }?.patterns.map(\.label)
        }
        XCTAssertEqual(patterns("/T"), DiskLeftoverPattern.temp.map(\.label))
        XCTAssertEqual(patterns("/X"), ["Chrome launch copies"])
        XCTAssertEqual(patterns("/C"), [])
    }

    private func dir(_ name: String) throws -> String {
        let path = root + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}
