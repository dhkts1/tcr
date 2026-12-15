import Darwin
import XCTest

@testable import TcrBarCore

/// `BulkAttributeSizer` against real files in a temp directory, built with the
/// tools a person uses (`ln`, `ln -s`, `cp -c`, `ditto`), so the numbers are
/// APFS's and not a model of it. Where a figure is a claim about what deleting
/// frees, the test deletes and reads `statfs` before and after: it checks the
/// disk, not the sizer's arithmetic. The mixed and launch-copy fixtures are
/// ports of the 2026-12-14 research scripts (`fx2.sh`, `chrome.sh`).
final class DiskSizerTests: XCTestCase {
    private var root = ""
    private let mb: Int64 = 1 << 20

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("disk-sizer-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = try XCTUnwrap(DiskSizerTests.realpath(base.path))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Plain, sparse, compressed

    func testPlainFilesAreFreedInFullOnTheDisk() throws {
        let item = try dir("plain")
        try write(item + "/a.bin", bytes: 192 * mb)
        try write(item + "/sub/b.bin", bytes: 64 * mb)
        let usage = try measure(item)
        XCTAssertEqual(usage.counts.files, 2)
        XCTAssertGreaterThanOrEqual(usage.allocated, 256 * mb)
        XCTAssertEqual(usage.freed, usage.allocated)
        let gained = try freeSpaceGained(near: usage.freed) {
            try FileManager.default.removeItem(atPath: item)
        }
        XCTAssertEqual(Double(gained), Double(usage.freed), accuracy: Double(64 * mb))
    }

    /// `mkfile -n` style: 1 GiB long, 4 KiB written. `du -A` would say 1 GiB.
    func testASparseFileCountsItsAllocatedBlocksNotItsLength() throws {
        let item = try dir("sparse")
        let path = item + "/hole.img"
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: nil))
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try handle.seek(toOffset: UInt64(1 << 30))
        try handle.write(contentsOf: Data(repeating: 7, count: 4096))
        try handle.close()
        let usage = try measure(item)
        XCTAssertLessThan(usage.allocated, mb, "a sparse file was counted at its logical length")
        XCTAssertEqual(usage.counts.sparse, 1)
    }

    /// A decmpfs file reads PRIVATESIZE 0 (measured); its allocation is what
    /// deleting it frees. `--noclone`, because ditto on APFS otherwise clones
    /// the source and compresses nothing.
    func testACompressedFileIsFreedAtItsCompressedAllocation() throws {
        let item = try dir("compressed")
        let source = root + "/plain-text"
        try Data(repeating: UInt8(ascii: "a"), count: Int(8 * mb)).write(to: URL(fileURLWithPath: source))
        try run("/usr/bin/ditto", "--noclone", "--hfsCompression", source, item + "/text")
        let usage = try measure(item)
        XCTAssertEqual(usage.counts.compressed, 1, "ditto did not produce a compressed file")
        XCTAssertLessThan(usage.allocated, mb)
        XCTAssertGreaterThan(usage.freed, 0, "a compressed file's freed read its PRIVATESIZE of 0")
        XCTAssertEqual(usage.freed, usage.allocated)
    }

    // MARK: Hard links

    func testAHardLinkPairInsideCountsOnceAndIsFreed() throws {
        let item = try dir("linked")
        try write(item + "/a.bin", bytes: 2 * mb)
        try run("/bin/ln", item + "/a.bin", item + "/b.bin")
        let usage = try measure(item)
        XCTAssertEqual(usage.counts.hardlinked, 1)
        XCTAssertLessThan(usage.allocated, 2 * mb + 64 * 1024, "the inode was counted once per name")
        XCTAssertGreaterThanOrEqual(usage.freed, 2 * mb)
        XCTAssertTrue(usage.partial.isEmpty)
    }

    /// One name inside, one outside: the row occupies the inode, frees nothing
    /// alone (the disk agrees), and frees it as a set with the other row.
    func testAHardLinkSplitAcrossTwoRowsIsFreedOnlyByTheSet() throws {
        let item = try dir("half")
        let other = try dir("other")
        try write(item + "/a.bin", bytes: 256 * mb)
        try run("/bin/ln", item + "/a.bin", other + "/a.bin")
        let usage = try measure(item)
        let otherUsage = try measure(other)
        XCTAssertGreaterThanOrEqual(usage.allocated, 256 * mb)
        XCTAssertEqual(usage.freed, 0, "a file still linked outside the row was counted as freed")
        XCTAssertEqual(usage.partial.map(\.kind), [.link])
        let both = DiskUsage.combined([("half", usage), ("other", otherUsage)])
        XCTAssertGreaterThanOrEqual(both.freed, 256 * mb, "the set holding both names did not free the inode")
        XCTAssertTrue(both.partial.isEmpty)
        // Other processes move free space too (+77 MB seen here), so the first
        // delete is judged against the second in the same test, not a bound.
        let first = try freeSpaceGained(expectingNothing: true) {
            try FileManager.default.removeItem(atPath: item)
        }
        let last = try freeSpaceGained { try FileManager.default.removeItem(atPath: other) }
        XCTAssertGreaterThan(last, 192 * mb, "statfs did not see the last name's 256 MiB come back")
        XCTAssertLessThan(first, last / 2, "deleting one name freed \(first) bytes, the last \(last)")
    }

    /// Cargo hard-links `deps/<bin>-<hash>` to `<bin>`; cargo 1.100 clones it
    /// instead. Either way both names are in `target/`: du counts the clone
    /// twice, freed counts it once.
    func testCargosLinkedAndClonedBinariesAreBuildOutputFreedOnce() throws {
        let item = try dir("crate")
        try write(item + "/Cargo.toml", bytes: 20)
        try write(item + "/target/CACHEDIR.TAG", bytes: 100)
        try write(item + "/target/debug/deps/x-0123abcd", bytes: 3 * mb)
        try run("/bin/ln", item + "/target/debug/deps/x-0123abcd", item + "/target/debug/x")
        try write(item + "/target/release/deps/y-4567", bytes: 5 * mb)
        try run("/bin/cp", "-c", item + "/target/release/deps/y-4567", item + "/target/release/y")
        let usage = try measure(item)
        let target = try XCTUnwrap(usage.buildOutputs.first)
        XCTAssertEqual(usage.buildOutputs.count, 1)
        XCTAssertEqual(target.relativePath, "target")
        XCTAssertEqual(target.kind, .cargo)
        XCTAssertGreaterThanOrEqual(target.allocated, 13 * mb, "du counts the clone pair twice")
        XCTAssertLessThan(target.allocated, 13 * mb + 64 * 1024, "the hard-linked pair counted twice")
        XCTAssertGreaterThanOrEqual(target.freed, 8 * mb)
        XCTAssertLessThan(target.freed, 8 * mb + 64 * 1024)
    }

    // MARK: Build-output table

    func testATargetFolderWithoutCargosTagIsSource() throws {
        let item = try dir("not-cargo")
        try write(item + "/Cargo.toml", bytes: 10)
        try write(item + "/target/file", bytes: 1024)
        XCTAssertTrue(try measure(item).buildOutputs.isEmpty)
    }

    func testTheBuildOutputTableNamesEachKindAndNestsNone() throws {
        let item = try dir("mixed")
        try write(item + "/apps/macos/.build/debug/obj.o", bytes: mb)
        try write(item + "/web/node_modules/dep/index.js", bytes: 2048)
        try write(item + "/web/node_modules/dep/node_modules/inner/x.js", bytes: 2048)
        try write(item + "/site/.next/cache/x", bytes: 2048)
        try write(item + "/ios/DerivedData/Build/x", bytes: 2048)
        let usage = try measure(item)
        let byPath = Dictionary(uniqueKeysWithValues: usage.buildOutputs.map { ($0.relativePath, $0.kind) })
        XCTAssertEqual(
            byPath,
            [
                "apps/macos/.build": .swiftpm, "web/node_modules": .node, "site/.next": .next,
                "ios/DerivedData": .xcode,
            ])
    }

    func testABuildRoleMakesTheWholeDirectoryBuildOutput() throws {
        let item = try dir("cache")
        try write(item + "/blob", bytes: mb)
        let usage = try measure(item, role: .build(.whole))
        XCTAssertEqual(usage.buildOutputs.map(\.relativePath), ["."])
        XCTAssertEqual(usage.buildOutputAllocated, usage.allocated)
    }

    // MARK: Symlinks

    /// A link counts as the link; its target is never followed or counted.
    func testSymlinksAreNeverFollowedAndALinkOutIsMarked() throws {
        let item = try dir("links")
        try write(root + "/outside.bin", bytes: 16 * mb)
        try write(item + "/inside.bin", bytes: 1024)
        try run("/bin/ln", "-s", "../outside.bin", item + "/out")
        try run("/bin/ln", "-s", "inside.bin", item + "/in")
        try run("/bin/ln", "-s", root, item + "/dir-out")
        try run("/bin/ln", "-s", "/nonexistent", item + "/dangling")
        let usage = try measure(item)
        XCTAssertEqual(usage.counts.symlinks, 4)
        XCTAssertEqual(usage.counts.externalSymlinks, 3)
        XCTAssertLessThan(usage.allocated, mb, "a symlink's target was counted")
    }

    // MARK: Clones

    /// A `cp -c` clone of a file elsewhere frees nothing alone, and the disk
    /// agrees; deleting the last copy then frees the blocks, which is the
    /// positive control that `statfs` can see a delete at all.
    func testACloneOfAFileElsewhereFreesNothingOnTheDisk() throws {
        let original = try dir("original")
        let cloned = try dir("cloned")
        let size: Int64 = 256 * mb
        try write(original + "/big.bin", bytes: size)
        try run("/bin/cp", "-c", original + "/big.bin", cloned + "/big.bin")
        let usage = try measure(cloned)
        XCTAssertEqual(usage.counts.cloned, 1, "cp -c did not produce a full clone")
        XCTAssertGreaterThanOrEqual(usage.allocated, size)
        XCTAssertEqual(usage.freed, 0, "a clone's shared blocks were counted as freed")
        let cloneFreed = try freeSpaceGained(expectingNothing: true) {
            try FileManager.default.removeItem(atPath: cloned)
        }
        XCTAssertLessThan(cloneFreed, 64 * mb, "deleting the clone freed \(cloneFreed) bytes on disk")
        let last = try measure(original)
        XCTAssertGreaterThanOrEqual(last.freed, size, "the last copy owns its blocks again")
        let lastFreed = try freeSpaceGained { try FileManager.default.removeItem(atPath: original) }
        XCTAssertGreaterThan(lastFreed, size - 64 * mb, "statfs did not see a 256 MiB delete")
    }

    /// Three-way full clone, all inside: du says three times, freed says once,
    /// and the disk gets once back.
    func testAWholeCloneGroupInsideIsFreedOnceOnTheDisk() throws {
        let item = try dir("group")
        let size: Int64 = 256 * mb
        try write(item + "/a.bin", bytes: size)
        try run("/bin/cp", "-c", item + "/a.bin", item + "/b.bin")
        try run("/bin/mkdir", item + "/sub")
        try run("/bin/cp", "-c", item + "/a.bin", item + "/sub/c.bin")
        let usage = try measure(item)
        XCTAssertEqual(usage.counts.cloned, 3)
        XCTAssertGreaterThanOrEqual(usage.allocated, 3 * size, "size is du's, a clone at its full size")
        XCTAssertEqual(Double(usage.freed), Double(size), accuracy: Double(mb))
        let gained = try freeSpaceGained(near: usage.freed) {
            try FileManager.default.removeItem(atPath: item)
        }
        XCTAssertEqual(Double(gained), Double(usage.freed), accuracy: Double(64 * mb))
    }

    /// A clone rewritten in part gets its own clone id with a count of 1 while
    /// still sharing blocks with its source (measured 2026-12-14): only the
    /// rewritten bytes are its own.
    func testAPartlyRewrittenCloneFreesOnlyItsRewrittenBytes() throws {
        let source = try dir("src")
        let item = try dir("partial")
        try write(source + "/a.bin", bytes: 64 * mb)
        try run("/bin/cp", "-c", source + "/a.bin", item + "/a.bin")
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: item + "/a.bin"))
        try handle.write(contentsOf: Data(repeating: 1, count: Int(4 * mb)))
        try handle.close()
        let usage = try measure(item)
        XCTAssertLessThan(usage.freed, 8 * mb, "a partial clone's shared blocks were counted as freed")
        XCTAssertGreaterThanOrEqual(usage.freed, 4 * mb - 64 * 1024)
    }

    /// A file that is a hard link AND a full clone: the link is resolved
    /// first, then the inode counts once in its clone group. With the clone
    /// outside, both names inside still free nothing; with it inside too, the
    /// blocks are freed once.
    func testAHardLinkedCloneIsResolvedLinkFirstThenCloneGroup() throws {
        let item = try dir("linkclone")
        try write(item + "/a.bin", bytes: 16 * mb)
        try run("/bin/cp", "-c", item + "/a.bin", root + "/b.bin")
        try run("/bin/ln", item + "/a.bin", item + "/a2.bin")
        let linkedOnly = try measure(item)
        XCTAssertEqual(linkedOnly.freed, 0, "the clone outside still holds the blocks")
        try run("/bin/mv", root + "/b.bin", item + "/b.bin")
        let all = try measure(item)
        XCTAssertEqual(Double(all.freed), Double(16 * mb), accuracy: Double(mb), "freed \(all.freed)")
    }

    /// `chrome.sh` phase B: five launch copies of an app that was since
    /// replaced. Each copy alone frees 0; the five as a set free the app once,
    /// and deleting all five gives that back on the disk.
    func testLaunchCopiesFreeNothingAloneAndTheAppOnceTogether() throws {
        let app = try dir("apps/Thing.app/Contents")
        for index in 0..<8 { try write(app + "/MacOS/part\(index)", bytes: 32 * mb) }
        var copies: [String] = []
        for index in 0..<5 {
            let copy = try dir("X/com.example.Thing.code_sign_clone/code_sign_clone.\(index)")
            try run("/bin/cp", "-c", "-R", root + "/apps/Thing.app", copy + "/")
            copies.append(copy)
        }
        try FileManager.default.removeItem(atPath: root + "/apps")
        let each = try copies.map { try measure($0) }
        for usage in each {
            XCTAssertEqual(usage.freed, 0, "one launch copy alone was counted as freeing blocks")
        }
        let set = DiskUsage.combined(each.map { ("", $0) })
        XCTAssertEqual(Double(set.freed), Double(256 * mb), accuracy: Double(mb))
        XCTAssertGreaterThanOrEqual(set.allocated, 5 * 256 * mb, "du counts each copy in full")
        let gained = try freeSpaceGained(near: set.freed) {
            try FileManager.default.removeItem(atPath: root + "/X")
        }
        XCTAssertEqual(Double(gained), Double(set.freed), accuracy: Double(64 * mb))
    }

    /// `fx2.sh`: every rule in one tree, and the freed figure against the disk.
    func testTheMixedResearchFixtureFreesWhatTheDiskSays() throws {
        let item = try dir("fx2/root")
        let out = try dir("fx2/outside")
        try write(item + "/big", bytes: 100 * mb)
        try run("/bin/mkdir", "-p", item + "/a/b")
        try run("/bin/cp", "-c", item + "/big", item + "/a/big.c1")
        try run("/bin/cp", "-c", item + "/big", item + "/a/b/big.c2")  // 3-way, inside: 100 MiB
        try write(item + "/half", bytes: 50 * mb)
        try run("/bin/cp", "-c", item + "/half", out + "/half.out")  // split clone: 0
        try write(item + "/hl", bytes: 10 * mb)
        try run("/bin/ln", item + "/hl", item + "/a/hl.2")  // both names inside: 10 MiB
        try write(item + "/hlo", bytes: 20 * mb)
        try run("/bin/ln", item + "/hlo", out + "/hlo.out")  // a name outside: 0
        try write(item + "/p64", bytes: 32 * mb)
        try run("/bin/cp", "-c", item + "/p64", out + "/p64.out")
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: item + "/p64"))
        try handle.write(contentsOf: Data(repeating: 9, count: Int(4 * mb)))  // diverged: 4 MiB
        try handle.close()
        try write(out + "/target8", bytes: 8 * mb)
        try run("/bin/ln", "-s", out + "/target8", item + "/sl-out")
        try run("/bin/ln", "-s", "big", item + "/sl-in")
        try write(item + "/plain5", bytes: 5 * mb)  // plain: 5 MiB
        let usage = try measure(item)
        XCTAssertEqual(Double(usage.freed), Double(119 * mb), accuracy: Double(mb))
        let gained = try freeSpaceGained(near: usage.freed) {
            try FileManager.default.removeItem(atPath: item)
        }
        XCTAssertEqual(Double(gained), Double(usage.freed), accuracy: Double(64 * mb))
    }

    // MARK: Git, walking, combining

    func testAWorktreesGitPointerFileIsMarkedAndItsObjectsAreNotHere() throws {
        let item = try dir("wt")
        try Data("gitdir: /elsewhere/.git/worktrees/wt\n".utf8).write(
            to: URL(fileURLWithPath: item + "/.git"))
        try write(item + "/README", bytes: 100)
        let usage = try measure(item)
        XCTAssertTrue(usage.gitIsPointer)
        XCTAssertLessThan(usage.git, 64 * 1024)
    }

    func testACheckoutsGitDirectoryIsItsOwnBucket() throws {
        let item = try dir("checkout")
        try write(item + "/.git/objects/pack/p.pack", bytes: 2 * mb)
        try write(item + "/src.swift", bytes: 100)
        let usage = try measure(item)
        XCTAssertFalse(usage.gitIsPointer)
        XCTAssertGreaterThanOrEqual(usage.git, 2 * mb)
    }

    /// Touched is the newest SOURCE edit: a fresh build does not make an old
    /// worktree look worked-on.
    func testTouchedIgnoresBuildOutput() throws {
        let item = try dir("touched")
        try write(item + "/Cargo.toml", bytes: 1)
        try write(item + "/target/CACHEDIR.TAG", bytes: 10)
        let old = Date(timeIntervalSinceNow: -30 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: item + "/Cargo.toml")
        let usage = try measure(item)
        XCTAssertLessThan(abs(try XCTUnwrap(usage.newestSource).timeIntervalSince(old)), 2)
        XCTAssertGreaterThan(try XCTUnwrap(usage.newestAny).timeIntervalSince(old), 86_400)
    }

    func testAShallowWalkCountsOnlyTheTopLevelFiles() throws {
        let item = try dir("shallow")
        try write(item + "/top", bytes: mb)
        try write(item + "/deep/below", bytes: 8 * mb)
        let usage = try BulkAttributeSizer().measure(
            path: item, role: .source, shallow: true, isCancelled: { false })
        XCTAssertEqual(usage.counts.files, 1)
        XCTAssertLessThan(usage.allocated, 2 * mb)
    }

    func testACancelledWalkThrowsRatherThanReportingAPartialSize() throws {
        let item = try dir("cancel")
        for index in 0..<200 { try write(item + "/d\(index)/f", bytes: 10) }
        XCTAssertThrowsError(
            try BulkAttributeSizer().measure(path: item, role: .source, shallow: false, isCancelled: { true })
        ) { error in
            XCTAssertEqual((error as? DirectorySizerError)?.errno, ECANCELED)
        }
    }

    /// Past the cap, the largest partial identities are kept and freed says
    /// it is a lower bound ("at least").
    func testCombiningPastTheIdentityCapMarksFreedALowerBound() {
        var part = DiskUsage()
        part.setPartial(
            (0..<(DiskUsage.identityCap + 10)).map {
                SharedIdentity(kind: .clone, key: UInt64($0), seen: 1, expected: 2, bytes: Int64($0))
            })
        XCTAssertTrue(part.freedIsLowerBound)
        XCTAssertEqual(part.partial.count, DiskUsage.identityCap)
        XCTAssertEqual(part.partial.first?.bytes, Int64(DiskUsage.identityCap + 9))
        XCTAssertTrue(DiskUsage.combined([("", part)]).freedIsLowerBound)
    }

    func testARowThatCannotBeOpenedThrows() {
        XCTAssertThrowsError(try measure(root + "/missing"))
    }

    func testTheRowItselfBeingASymlinkIsRefused() throws {
        let real = try dir("real")
        try run("/bin/ln", "-s", real, root + "/alias")
        XCTAssertThrowsError(try measure(root + "/alias"))
    }

    func testNormalizeFoldsDotsWithoutTouchingTheDisk() {
        XCTAssertEqual(BulkWalk.normalize("/a/b/../c/./d"), "/a/c/d")
        XCTAssertEqual(BulkWalk.normalize("/a/../../x"), "/x")
    }

    // MARK: Helpers

    private func measure(_ path: String, role: DiskPartRole = .source) throws -> DiskUsage {
        try BulkAttributeSizer().measure(path: path, role: role, shallow: false, isCancelled: { false })
    }

    private func dir(_ name: String) throws -> String {
        let path = root + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// Incompressible bytes, so APFS stores what was written.
    private func write(_ path: String, bytes: Int64) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var data = Data(count: Int(bytes))
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, Int(bytes)) }
        try data.write(to: URL(fileURLWithPath: path))
    }

    private func run(_ tool: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments) failed")
    }

    /// Free bytes on the temp volume after `body` minus before. Other
    /// processes write too, so callers compare with a tolerance; APFS settles
    /// a delete within a moment, so this polls briefly toward the larger value.
    /// `expectingNothing` takes one reading after `sync`: the largest of ten
    /// polls, right for a delete that settles late, picks up other processes'
    /// frees when the delete itself should free nothing (204 MB seen once).
    /// Free space after `body` less before it. The volume is shared: other
    /// processes free and write all the time (a CI runner read 678 MB for a
    /// 256 MiB delete, 2026-12-15), so no reading is kept for being largest.
    /// - `expectingNothing`: ONE reading after `sync`, for the caller to judge
    ///   against a positive control in the same test.
    /// - `near`: the reading closest to the figure under test, polled while APFS
    ///   settles and stopping once one is within a tolerance of it. A sizer
    ///   that is wrong is wrong in every reading; noise is not in all of them.
    /// - neither: the largest of the settling polls, for a lower bound only.
    private func freeSpaceGained(
        expectingNothing: Bool = false, near expected: Int64? = nil, _ body: () throws -> Void
    ) throws -> Int64 {
        sync()
        let before = try freeBytes()
        try body()
        sync()
        var gained = try freeBytes() - before
        guard !expectingNothing else { return gained }
        for _ in 0..<10 {
            if let expected, abs(gained - expected) <= 32 * mb { break }
            usleep(100_000)
            let reading = try freeBytes() - before
            if let expected {
                if abs(reading - expected) < abs(gained - expected) { gained = reading }
            } else {
                gained = max(gained, reading)
            }
        }
        return gained
    }

    private func freeBytes() throws -> Int64 {
        var fs = statfs()
        guard statfs(root, &fs) == 0 else { throw DirectorySizerError(path: root, errno: errno) }
        return Int64(fs.f_bavail) * Int64(fs.f_bsize)
    }

    static func realpath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
