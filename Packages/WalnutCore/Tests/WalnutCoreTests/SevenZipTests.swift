import XCTest
@testable import WalnutCore

/// Encrypted 7z and RAR, and everything else that falls through to 7-Zip.
final class SevenZipTests: ExtractionTestCase {
    private func reset() throws {
        for name in contents(of: out) { try FileManager.default.removeItem(at: out.appendingPathComponent(name)) }
    }

    func testEncrypted7z() throws {
        for name in ["enc-basic.7z", "enc-names.7z", "enc-stored.7z"] {
            let delegate = ScriptedDelegate(passwords: ["walnut"])
            let result = try extract(name, delegate: delegate)
            XCTAssertEqual(delegate.wrongFlags, [false], "\(name) should ask once")
            try assertBasicTree(result)
            XCTAssertEqual(try permissions(result.folder.appendingPathComponent("run.sh")), 0o755, name)
            XCTAssertEqual(result.byteCount, 15 + 76_000 + 8 + 18, name)
            try reset()
        }
    }

    func testRetryAfterWrongPassword() throws {
        for name in ["enc-basic.7z", "enc-names.7z", "enc-stored.7z"] {
            let delegate = ScriptedDelegate(passwords: ["nope", "", "Walnut", "walnut"])
            let result = try extract(name, delegate: delegate)
            XCTAssertEqual(delegate.wrongFlags, [false, true, true, true], name)
            try assertBasicTree(result)
            // Nothing from the failed attempts may be left over or counted.
            XCTAssertEqual(result.byteCount, 15 + 76_000 + 8 + 18, name)
            XCTAssertEqual(result.renamedCount, 0, name)
            try reset()
        }
    }

    func testUnicodePassword() throws {
        try assertBasicTree(extract("enc-unicode-password.7z", delegate: ScriptedDelegate(passwords: ["pässwörd 🌰"])))
    }

    func testEncryptedRar() throws {
        for name in ["la-rar4-solid-encrypted.rar", "la-rar4-solid-encrypted-names.rar",
                     "la-rar5-solid-encrypted.rar", "la-rar5-solid-encrypted-names.rar",
                     "la-rar4-encrypted-names.rar", "la-rar5-encrypted-names.rar"] {
            let delegate = ScriptedDelegate(passwords: ["wrong", "password"])
            let folder = try extract(name, delegate: delegate).folder
            XCTAssertEqual(delegate.wrongFlags, [false, true], name)
            XCTAssertEqual(contents(of: folder), ["a.txt", "b.txt", "c.txt", "d.txt"], name)
            for letter in ["a", "b", "c", "d"] {
                XCTAssertEqual(try text(folder.appendingPathComponent("\(letter).txt")), "This is from \(letter).txt", name)
            }
            try reset()
        }
    }

    func testSeveralPasswordsInOneArchive() throws {
        for name in ["la-rar4-encrypted.rar", "la-rar5-encrypted.rar"] {
            let delegate = ScriptedDelegate(passwords: ["password", "password2"])
            let result = try extract(name, delegate: delegate)
            XCTAssertEqual(delegate.wrongFlags, [false, true], name)
            XCTAssertEqual(try text(result.folder.appendingPathComponent("b.txt")), "This is from b.txt", name)
            XCTAssertEqual(try text(result.folder.appendingPathComponent("d.txt")), "This is from d.txt", name)
            XCTAssertEqual(result.fileCount, 4, name)
            try reset()
        }
        let folder = try extract("enc-two-passwords.7z", delegate: ScriptedDelegate(passwords: ["first", "second"])).folder
        XCTAssertEqual(contents(of: folder), ["hello.txt", "run.sh"])
    }

    func testCancellingThePrompt() {
        for name in ["enc-basic.7z", "enc-names.7z", "la-rar4-encrypted.rar", "la-rar5-solid-encrypted-names.rar"] {
            assertFails(name, .cancelled, delegate: ScriptedDelegate(passwords: [nil]))
            assertFails(name, .cancelled, delegate: ScriptedDelegate(passwords: ["nope", nil]))
        }
    }

    func testDamagedEncryptedArchiveDoesNotAskForever() {
        let delegate = ScriptedDelegate(passwords: Array(repeating: "walnut", count: 10))
        assertFails("enc-corrupt.7z", .wrongPasswordOrDamaged, delegate: delegate)
        XCTAssertEqual(delegate.wrongFlags, [false, true])
    }

    func testSolidRar4() throws {
        XCTAssertEqual(contents(of: try extract("solid-rar4.rar").folder), ["test.txt", "testdir", "testemptydir", "testlink"])
    }

    // MARK: Safety, through this decoder

    func testHostileEncryptedArchives() throws {
        for name in ["enc-traversal.7z", "enc-symlink-escape.7z"] {
            XCTAssertThrowsError(try extract(name, delegate: ScriptedDelegate(passwords: ["walnut"]))) {
                guard case ExtractionError.unsafePath = $0 else { return XCTFail("\(name): \($0)") }
            }
            XCTAssertEqual(contents(of: out), [], name)
            XCTAssertEqual(contents(of: sandbox), ["out"], name)
        }
        let folder = try extract("enc-symlink.7z", delegate: ScriptedDelegate(passwords: ["walnut"])).folder
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("link").path), "hello.txt")
    }

    func testEncryptedBombAsks() {
        var limits = ExtractionLimits()
        limits.askAboveBytes = 1_000_000
        let delegate = ScriptedDelegate(passwords: ["walnut"], allowLargeOutput: false)
        assertFails("enc-bomb.7z", .cancelled, delegate: delegate, limits: limits)
        XCTAssertEqual(delegate.questions.count, 1)
    }

    func testOnItsOwnItRejectsTheSameArchives() {
        extractors = [SevenZipExtractor()]
        assertUnsafe("traversal.rar")
        assertUnsafe("symlink-escape.rar")
        for name in ["corrupt.7z", "truncated.7z", "corrupt.rar", "truncated.rar", "corrupt-rar4.rar", "corrupt-rar5-compressed.rar"] {
            assertFails(name, .damaged)
        }
        assertFails("basic.zip", .unsupportedFormat)
    }

    /// Both decoders must agree on every archive that both can read.
    func testAgreesWithLibarchive() throws {
        func describe(_ folder: URL) throws -> [String] {
            let files = FileManager.default
            return try (files.subpaths(atPath: folder.path) ?? []).sorted().map { path in
                let full = folder.appendingPathComponent(path).path
                let attributes = try files.attributesOfItem(atPath: full)
                let type = attributes[.type] as! FileAttributeType
                let name = path.precomposedStringWithCanonicalMapping
                switch type {
                case .typeSymbolicLink: return "\(name) -> \(try files.destinationOfSymbolicLink(atPath: full))"
                case .typeDirectory: return "\(name)/"
                default:
                    let data = try Data(contentsOf: URL(fileURLWithPath: full))
                    let date = Int((attributes[.modificationDate] as! Date).timeIntervalSince1970)
                    return "\(name) \(data.count) \(data.hashValue) \(attributes[.posixPermissions]!) \(date)"
                }
            }
        }
        for name in ["basic.7z", "stored.rar", "la-rar4.rar", "la-rar4-compressed.rar", "la-rar4-unicode.rar", "la-rar5-compressed.rar",
                     "la-rar5-solid.rar", "la-rar5-unicode.rar", "la-rar5-symlink.rar", "la-rar5-hardlink.rar"] {
            extractors = [LibarchiveExtractor()]
            let first = try describe(extract(name).folder)
            extractors = [SevenZipExtractor()]
            let second = try describe(extract(name).folder)
            XCTAssertEqual(first, second, name)
            XCTAssertFalse(first.isEmpty, name)
            try reset()
        }
    }

    func testVersion() { XCTAssertEqual(SevenZipExtractor.version, "26.07") }
}
