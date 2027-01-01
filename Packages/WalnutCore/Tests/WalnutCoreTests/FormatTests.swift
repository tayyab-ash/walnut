import XCTest
@testable import WalnutCore

final class FormatTests: ExtractionTestCase {
    func testBasicTreeInEveryFormatWeCanCreate() throws {
        for name in ["basic.7z", "basic.iso", "basic.tar", "basic.tar.gz"] {
            let result = try extract(name)
            XCTAssertEqual(result.folder.lastPathComponent, "basic", name)
            try assertBasicTree(result)
            XCTAssertEqual(try permissions(result.folder.appendingPathComponent("run.sh")) & 0o700, 0o700, name)
            try FileManager.default.removeItem(at: result.folder)
        }
    }

    func testRar4() throws {
        let folder = try extract("la-rar4.rar").folder
        XCTAssertEqual(contents(of: folder), ["test.txt", "testdir", "testemptydir", "testlink"])
        XCTAssertEqual(try text(folder.appendingPathComponent("test.txt")), "test text document\r\n")
        XCTAssertEqual(try text(folder.appendingPathComponent("testlink")), "test text document\r\n")

        let compressed = try extract("la-rar4-compressed.rar").folder
        let page = compressed.appendingPathComponent("LibarchiveAddingTest.html")
        XCTAssertEqual(try Data(contentsOf: page).count, 20_111)
        XCTAssertTrue(try text(page).hasSuffix("</HTML>"))
    }

    func testRar5() throws {
        let compressed = try extract("la-rar5-compressed.rar").folder
        XCTAssertEqual(try Data(contentsOf: compressed.appendingPathComponent("test.bin")).count, 1200)
        XCTAssertEqual(try extract("la-rar5-solid.rar").fileCount, 7)

        let hardlink = try extract("la-rar5-hardlink.rar").folder
        XCTAssertEqual(try text(hardlink.appendingPathComponent("hardlink.txt")), try text(hardlink.appendingPathComponent("file.txt")))

        let symlink = try extract("la-rar5-symlink.rar").folder
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: symlink.appendingPathComponent("symlink.txt").path), "file.txt")

        let stored = try extract("stored.rar").folder
        XCTAssertEqual(try text(stored.appendingPathComponent("link")), "Hello, Walnut!\n")
        XCTAssertEqual(try text(stored.appendingPathComponent("Ünïcödé/日本語 🌰.txt")), "unicode\n")
    }

    func testUnicodeNamesInRar() throws {
        let rar4 = try extract("la-rar4-unicode.rar").folder
        XCTAssertTrue(contents(of: rar4).map(\.precomposedStringWithCanonicalMapping).contains("表だよ"), "\(contents(of: rar4))")
        XCTAssertTrue(contents(of: try extract("la-rar5-unicode.rar").folder).contains("👋🌎.txt"))
    }

    /// Otherwise accented files can't be opened on exFAT drives.
    func testNamesAreSpelledLikeMacOSDoes() throws {
        for name in ["basic.zip", "basic.tar", "stored.rar"] {
            let folder = try extract(name).folder
            let names = contents(of: folder).map { Array($0.utf8) }
            XCTAssertTrue(names.contains(Array("U\u{308}ni\u{308}co\u{308}de\u{301}".utf8)), name)
        }
        // These must keep their own shape: they aren't accents.
        XCTAssertEqual("\u{FA10}".asFileName.unicodeScalars.first, "\u{FA10}")
    }

    func testDamaged() {
        for name in ["corrupt.7z", "truncated.7z", "truncated.tar", "truncated.tar.gz", "corrupt.tar.gz",
                     "bad-checksum.tar.gz", "truncated.iso", "corrupt.rar",
                     "corrupt-rar4.rar", "corrupt-rar5-compressed.rar", "truncated.rar"] {
            assertFails(name, .damaged)
        }
    }

    func testSplitArchivesSaySo() {
        assertFails("la-rar4-volume.rar", .splitArchive)
        assertFails("la-rar5-volume.rar", .splitArchive)
    }

    func testPlainGzipIsNotATar() throws {
        let gz = sandbox.appendingPathComponent("note.gz")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-c", try fixture("plain.txt").path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        try pipe.fileHandleForReading.readDataToEndOfFile().write(to: gz)
        XCTAssertThrowsError(try extract(gz)) {
            guard case ExtractionError.unsupportedFeature = $0 else { return XCTFail("\($0)") }
        }
    }

    func testFolderNames() {
        for (file, folder) in [
            "a.zip": "a", "a.tar.gz": "a", "a.b.TGZ": "a.b", "photos.2024.7z": "photos.2024", "noext": "noext",
            ".zip": "Archive", "..tar": "Archive", ".hidden.zip": "hidden", "日本.rar": "日本",
        ] {
            XCTAssertEqual(ArchiveFormat.folderName(for: URL(fileURLWithPath: "/x/" + file)), folder, file)
        }
    }

    func testBundledLibraryVersions() {
        XCTAssertEqual([Libraries.libarchive, Libraries.liblzma, Libraries.sevenZip], ["3.8.12", "5.8.5", "26.07"])
        XCTAssertTrue(LibarchiveExtractor.version.contains("libarchive 3.8.12"), LibarchiveExtractor.version)
        XCTAssertTrue(LibarchiveExtractor.version.contains("liblzma/5.8.5"), LibarchiveExtractor.version)
    }
}
