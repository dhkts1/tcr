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

    func testGroupKeysFoldTheGeneratedPartOnly() {
        XCTAssertEqual(
            DiskRoots.groupKey("playwright_chromiumdev_profile-AbC123"), "playwright_chromiumdev_profile-*")
        XCTAssertEqual(DiskRoots.groupKey("code_sign_clone.aB3xYz"), "code_sign_clone.*")
        XCTAssertEqual(DiskRoots.groupKey("scoped_dir12345_678"), "scoped_dir#_#")
        XCTAssertEqual(
            DiskRoots.groupKey("com.google.Chrome.code_sign_clone"), "com.google.Chrome.code_sign_clone")
        XCTAssertEqual(DiskRoots.groupKey("Homebrew"), "Homebrew")
        XCTAssertEqual(
            DiskRoots.groupKey("com.apple.AMPLibraryAgent"), "com.apple.AMPLibraryAgent", "a CamelCase name")
        XCTAssertEqual(DiskRoots.groupKey("tmp.aBcDeF"), "tmp.*")
        XCTAssertEqual(DiskRoots.groupKey("mark-17.log"), "mark-#.log")
    }

    func testListingMakesRowsGroupsLinksAndLaunchCopyHeaps() throws {
        let worktrees = try dir("worktrees")
        let personal = try dir("personal")
        let git = try dir("git")
        let caches = try dir("caches")
        _ = try dir("worktrees/feature-a")
        _ = try dir("worktrees/feature-b")
        _ = try dir("personal/app")
        try FileManager.default.createSymbolicLink(
            atPath: git + "/app", withDestinationPath: personal + "/app")
        for suffix in ["AbC123", "XyZ789", "Qq1Ww2"] {
            _ = try dir("caches/playwright_chromiumdev_profile-\(suffix)")
        }
        _ = try dir("caches/Homebrew")
        for index in 0..<3 {
            _ = try dir("caches/com.example.Thing.code_sign_clone/code_sign_clone.\(index)aBcDeF")
        }
        let roots = DiskRoots(roots: [
            DiskRoot(kind: .worktrees, path: worktrees), DiskRoot(kind: .checkouts, path: personal),
            DiskRoot(kind: .checkouts, path: git),
            DiskRoot(kind: .caches, path: caches, groupsLookAlikes: true),
        ])
        let listed = roots.list().map(\.ref)
        let byName = Dictionary(grouping: listed, by: \.name).compactMapValues {
            $0.first { $0.linkTarget == nil }
        }
        XCTAssertEqual(listed.filter { $0.name == "app" }.count, 2, "the checkout and its link are both rows")
        XCTAssertEqual(
            Set(byName.keys),
            [
                "feature-a", "feature-b", "app", "playwright_chromiumdev_profile-…", "Homebrew",
                "com.example.Thing.code_sign_clone",
            ])
        let link = try XCTUnwrap(roots.list().first { $0.ref.linkTarget != nil })
        XCTAssertEqual(
            link.ref.linkTarget, personal + "/app", "a symlinked checkout must say where it points")
        XCTAssertEqual(byName["playwright_chromiumdev_profile-…"]?.members.count, 3)
        XCTAssertEqual(byName["com.example.Thing.code_sign_clone"]?.members.count, 3)
        XCTAssertEqual(byName["Homebrew"]?.members, [])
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
    }

    private func dir(_ name: String) throws -> String {
        let path = root + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}
