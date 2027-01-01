import XCTest
@testable import WalnutCore

final class SafetyTests: ExtractionTestCase {
    func testPathTraversalAndAbsolutePaths() {
        for name in ["traversal.zip", "inner-traversal.zip", "absolute.zip", "windows-absolute.zip",
                     "traversal.tar", "absolute.tar.gz", "traversal.rar"] {
            assertUnsafe(name)
        }
    }

    func testSymlinkEscapes() {
        for name in ["symlink-escape.zip", "symlink-absolute.zip", "symlink-through.zip", "symlink-through-inside.zip",
                     "symlink-chain.zip", "symlink-loop.zip", "symlink-escape.tar", "symlink-escape.rar"] {
            assertUnsafe(name)
        }
    }

    func testHardlinkEscapes() {
        assertUnsafe("hardlink-escape.tar")
        assertUnsafe("hardlink-absolute.tar")
        assertFails("hardlink-via-symlink.tar", .damaged)
    }

    func testLinksThatStayInsideWork() throws {
        let zip = try extract("symlink-ok.zip").folder
        XCTAssertEqual(try text(zip.appendingPathComponent("link")), "linked")
        XCTAssertEqual(try text(zip.appendingPathComponent("real/up/file.txt")), "linked")
        let tar = try extract("hardlink-ok.tar").folder
        XCTAssertEqual(try text(tar.appendingPathComponent("b.txt")), "shared")
    }

    func testSpecialFilesAreSkippedAndSetuidDropped() throws {
        XCTAssertEqual(contents(of: try extract("special.tar").folder), ["a.txt"])
        XCTAssertEqual(try permissions(extract("setuid.zip").folder.appendingPathComponent("tool")), 0o755)
    }

    // MARK: Archive bombs and disk space

    private func smallLimits() -> ExtractionLimits {
        var limits = ExtractionLimits()
        limits.askAboveBytes = 1_000_000
        return limits
    }

    func testBombAsksAndStopsWhenRefused() throws {
        let delegate = ScriptedDelegate(allowLargeOutput: false)
        assertFails("bomb.zip", .cancelled, delegate: delegate, limits: smallLimits())
        XCTAssertEqual(delegate.questions.count, 1)
        // Stopped near the limit, not after writing everything.
        XCTAssertLessThan(try XCTUnwrap(delegate.questions.first).bytesSoFar, 2_000_000)
    }

    func testBombContinuesWhenAllowed() throws {
        let delegate = ScriptedDelegate(allowLargeOutput: true)
        XCTAssertEqual(try extract("bomb.zip", delegate: delegate, limits: smallLimits()).byteCount, 20_000_000)
        XCTAssertGreaterThanOrEqual(delegate.questions.count, 1)
    }

    func testNormalCompressionDoesNotAsk() throws {
        var limits = smallLimits()
        limits.askAboveBytes = 10
        let delegate = ScriptedDelegate(allowLargeOutput: false)
        try extract("basic.zip", delegate: delegate, limits: limits)   // about 4:1
        XCTAssertEqual(delegate.questions, [])
    }

    func testTooManyItemsAsks() {
        var limits = ExtractionLimits()
        limits.askAboveItems = 3
        assertFails("basic.zip", .cancelled, delegate: ScriptedDelegate(allowLargeOutput: false), limits: limits)
    }

    func testDiskFullIsNoticedBeforeWriting() {
        var limits = ExtractionLimits()
        limits.reservedBytes = 1_000
        limits.availableBytes = { _ in 50_000 }
        assertFails("basic.zip", .diskFull, limits: limits)
        limits.availableBytes = { _ in 0 }
        assertFails("basic.zip", .diskFull, limits: limits)
    }

    /// Asking for the free space is slow, so it must not happen for every file.
    func testFreeSpaceIsNotCheckedForEveryFile() throws {
        nonisolated(unsafe) var checks = 0
        var limits = ExtractionLimits()
        limits.availableBytes = { _ in checks += 1; return 1 << 40 }
        try extract("basic.zip", limits: limits)
        XCTAssertLessThan(checks, 3)
    }

    // MARK: Cancel and clean-up

    func testCancelBeforeStart() throws {
        let task = ExtractionTask(archive: try fixture("basic.zip"), destination: out, delegate: nil)
        task.cancel()
        XCTAssertThrowsError(try task.run()) { XCTAssertEqual($0 as? ExtractionError, .cancelled) }
        XCTAssertEqual(contents(of: out), [])
    }

    func testCancelPartwayRemovesEverything() throws {
        let delegate = ScriptedDelegate(allowLargeOutput: true)
        let task = ExtractionTask(archive: try fixture("bomb.zip"), destination: out, delegate: delegate, limits: smallLimits())
        var hadStaging = false
        delegate.onLargeOutput = { [self] in
            hadStaging = !contents(of: out).isEmpty
            task.cancel()
        }
        XCTAssertThrowsError(try task.run()) { XCTAssertEqual($0 as? ExtractionError, .cancelled) }
        XCTAssertTrue(hadStaging, "should have been partway through")
        XCTAssertEqual(contents(of: out), [])
    }

    func testAbandonedFoldersAreRemovedButOthersAreNot() throws {
        let files = FileManager.default
        func make(_ name: String, lock: Bool) throws -> URL {
            let url = out.appendingPathComponent(name)
            try files.createDirectory(at: url, withIntermediateDirectories: false)
            if lock { try Data().write(to: url.appendingPathComponent("lock")) }
            return url
        }
        let abandoned = try make(".walnut-extract-\(UUID().uuidString)", lock: true)
        let busy = try make(".walnut-extract-\(UUID().uuidString)", lock: true)
        let noLock = try make(".walnut-extract-\(UUID().uuidString)", lock: false)
        let similar = try make(".walnut-extract-notes", lock: true)
        let fd = open(busy.appendingPathComponent("lock").path, O_RDWR)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { close(fd) }

        try extract("basic.zip")
        XCTAssertFalse(files.fileExists(atPath: abandoned.path))
        for kept in [busy, noLock, similar] { XCTAssertTrue(files.fileExists(atPath: kept.path), kept.lastPathComponent) }
    }

    // MARK: Permissions and missing files

    func testReadOnlyDestination() throws {
        chmod(out.path, 0o500)
        defer { chmod(out.path, 0o700) }
        XCTAssertThrowsError(try extract("basic.zip")) { XCTAssertEqual($0 as? ExtractionError, .noPermission(path: "out")) }
    }

    func testUnreadableAndMissingArchives() throws {
        let copy = sandbox.appendingPathComponent("secret.zip")
        try FileManager.default.copyItem(at: fixture("basic.zip"), to: copy)
        chmod(copy.path, 0)
        XCTAssertThrowsError(try extract(copy)) { XCTAssertEqual($0 as? ExtractionError, .noPermission(path: "secret.zip")) }
        XCTAssertThrowsError(try extract(sandbox.appendingPathComponent("gone.zip"))) {
            XCTAssertEqual($0 as? ExtractionError, .archiveMissing)
        }
        XCTAssertThrowsError(try extract(out)) { XCTAssertEqual($0 as? ExtractionError, .unsupportedFormat) }
    }

    // MARK: Quarantine

    private func quarantine(of url: URL) -> String? {
        let fd = open(url.path, O_RDONLY)
        defer { close(fd) }
        return Quarantine.read(fd).map { String(decoding: $0, as: UTF8.self) }
    }

    func testQuarantineIsCopiedToFilesAndFolders() throws {
        let archive = sandbox.appendingPathComponent("basic.zip")
        try FileManager.default.copyItem(at: fixture("basic.zip"), to: archive)
        let value = "0083;5f5e1000;Safari;11111111-2222-3333-4444-555555555555"
        XCTAssertEqual(setxattr(archive.path, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0)
        let expected = try XCTUnwrap(quarantine(of: archive))

        let folder = try extract(archive).folder
        XCTAssertEqual(quarantine(of: folder), expected)
        for path in ["hello.txt", "run.sh", "folder", "folder/data.bin", "folder/empty.txt", "Ünïcödé"] {
            XCTAssertEqual(quarantine(of: folder.appendingPathComponent(path)), expected, path)
        }
    }

    func testNoQuarantineWhenTheArchiveHasNone() throws {
        let archive = sandbox.appendingPathComponent("basic.zip")
        try Data(contentsOf: fixture("basic.zip")).write(to: archive)
        try XCTSkipIf(quarantine(of: archive) != nil, "this environment quarantines new files")
        XCTAssertNil(quarantine(of: try extract(archive).folder.appendingPathComponent("run.sh")))
    }

    // MARK: Progress

    func testProgressOnlyMovesForward() throws {
        let delegate = ScriptedDelegate()
        try extract("basic.7z", delegate: delegate)
        let fractions = delegate.progress.map(\.fraction)
        XCTAssertFalse(fractions.isEmpty)
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertTrue(fractions.allSatisfy { (0...1).contains($0) })
    }
}
