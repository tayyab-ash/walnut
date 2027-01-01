import XCTest
@testable import WalnutCore

final class ZipTests: ExtractionTestCase {
    func testBasic() throws {
        let result = try extract("basic.zip")
        XCTAssertEqual(result.folder.lastPathComponent, "basic")
        try assertBasicTree(result)
        XCTAssertEqual(result.byteCount, 15 + 76_000 + 8 + 18)
    }

    func testKeepsExecutableBitAndDate() throws {
        let folder = try extract("basic.zip").folder
        XCTAssertEqual(try permissions(folder.appendingPathComponent("run.sh")), 0o755)
        XCTAssertEqual(try permissions(folder.appendingPathComponent("hello.txt")), 0o644)
        let date = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("hello.txt").path)[.modificationDate] as? Date
        XCTAssertEqual(try XCTUnwrap(date).timeIntervalSince1970, 1_600_000_000, accuracy: 86_400)
    }

    func testNameConflictsNeverOverwrite() throws {
        let existing = out.appendingPathComponent("basic")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        try Data("mine".utf8).write(to: existing.appendingPathComponent("hello.txt"))
        XCTAssertEqual(try extract("basic.zip").folder.lastPathComponent, "basic 2")
        XCTAssertEqual(try extract("basic.zip").folder.lastPathComponent, "basic 3")
        XCTAssertEqual(try text(existing.appendingPathComponent("hello.txt")), "mine")
        XCTAssertEqual(contents(of: existing), ["hello.txt"])
    }

    func testConflictWithAFileOfTheSameName() throws {
        // An archive without an extension sits where its folder would go.
        let archive = out.appendingPathComponent("download")
        try FileManager.default.copyItem(at: fixture("basic.zip"), to: archive)
        XCTAssertEqual(try extract(archive).folder.lastPathComponent, "download 2")
    }

    func testDuplicateAndCaseOnlyNamesAllSurvive() throws {
        let result = try extract("same-names.zip")
        let texts = try contents(of: result.folder).map { try text(result.folder.appendingPathComponent($0)) }
        XCTAssertEqual(Set(texts), ["one", "two", "three"])
        XCTAssertGreaterThan(result.renamedCount, 0)
    }

    func testOldEncodedNames() throws {
        XCTAssertEqual(contents(of: try extract("cp437.zip").folder).map(\.precomposedStringWithCanonicalMapping), ["café.txt"])
    }

    func testLeavesOutMacResourceForks() throws {
        XCTAssertEqual(contents(of: try extract("macosx.zip").folder), ["a.txt"])
    }

    func testDamaged() {
        assertFails("corrupt.zip", .damaged)
        assertFails("truncated.zip", .damaged)
        assertFails("garbage.zip", .damaged)
        assertFails("file-as-folder.zip", .damaged)
    }

    func testUnsupported() {
        assertFails("plain.txt", .unsupportedFormat)
    }

    func testTooLongName() {
        assertFails("long-name.zip", .cannotWrite(name: String(repeating: "n", count: 300), reason: "The name is too long."))
    }
}

final class PasswordTests: ExtractionTestCase {
    func testBothZipEncryptions() throws {
        for name in ["zipcrypto.zip", "aes256.zip"] {
            let delegate = ScriptedDelegate(passwords: ["walnut"])
            let result = try extract(name, delegate: delegate)
            XCTAssertEqual(delegate.wrongFlags, [false], "\(name) should ask once")
            try assertBasicTree(result)
            try FileManager.default.removeItem(at: result.folder)
        }
    }

    func testRetryAfterWrongPassword() throws {
        for name in ["zipcrypto.zip", "aes256.zip"] {
            let delegate = ScriptedDelegate(passwords: ["nope", "", "Walnut", "walnut"])
            let result = try extract(name, delegate: delegate)
            XCTAssertEqual(delegate.wrongFlags, [false, true, true, true], name)
            try assertBasicTree(result)
            try FileManager.default.removeItem(at: result.folder)
        }
    }

    /// ZIP's own check is weak: about 1 in 256 wrong passwords passes it and
    /// then yields garbage. All of them must lead back to the prompt.
    func testWrongPasswordsThatPassTheWeakCheck() throws {
        let guesses = (0..<1500).map { "guess\($0)" }
        let delegate = ScriptedDelegate(passwords: guesses + ["walnut"])
        try assertBasicTree(extract("zipcrypto.zip", delegate: delegate))
        XCTAssertEqual(delegate.wrongFlags, [false] + Array(repeating: true, count: guesses.count))
    }

    func testCancellingThePrompt() {
        assertFails("zipcrypto.zip", .cancelled, delegate: ScriptedDelegate(passwords: [nil]))
        assertFails("aes256.zip", .cancelled, delegate: ScriptedDelegate(passwords: ["nope", nil]))
    }

    func testDamagedEncryptedZipDoesNotAskForever() {
        let delegate = ScriptedDelegate(passwords: Array(repeating: "walnut", count: 10))
        assertFails("corrupt-aes256.zip", .wrongPasswordOrDamaged, delegate: delegate)
        XCTAssertEqual(delegate.wrongFlags, [false, true])
    }
}
