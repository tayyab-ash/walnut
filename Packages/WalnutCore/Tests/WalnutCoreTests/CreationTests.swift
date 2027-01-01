import XCTest
@testable import WalnutCore

/// Lets a task cancel itself from its own progress callback.
private final class TaskBox: @unchecked Sendable {
    var task: CreationTask?
    private(set) var calls = 0
    func cancel() {
        calls += 1
        task?.cancel()
    }
}

final class CreationTests: ExtractionTestCase {
    private let files = FileManager.default
    private var source: URL { sandbox.appendingPathComponent("My Files") }

    private func write(_ text: String, to path: String) throws {
        let url = source.appendingPathComponent(path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func makeSource() throws {
        try write("hello\n", to: "hello.txt")
        try write("", to: "empty.txt")
        try write(String(repeating: "walnut ", count: 50_000), to: "sub/deep/big.txt")
        try write("unicode", to: "Ünïcödé/日本語 🌰.txt")
        try write("#!/bin/sh\n", to: "run.sh")
        try write("junk", to: "sub/.DS_Store")
        chmod(source.appendingPathComponent("run.sh").path, 0o755)
        try files.createDirectory(at: source.appendingPathComponent("empty folder"), withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "sub/deep/big.txt")
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: source.appendingPathComponent("hello.txt").path)
    }

    private func create(_ format: ArchiveOptions.Format, items: [URL]? = nil, name: String = "Made", password: String? = nil,
                        hidesNames: Bool = false, limits: ExtractionLimits = ExtractionLimits()) throws -> CreationResult {
        try CreationTask(items: items ?? [source], destination: out, name: name,
                         options: ArchiveOptions(format: format, password: password, hidesNames: hidesNames), limits: limits).run()
    }

    /// Runs a macOS command and returns its exit code and output.
    private func tool(_ path: String, _ arguments: [String]) throws -> (code: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func assertRoundTrip(_ result: CreationResult, passwords: [String?] = [], _ label: String) throws {
        let folder = try extract(result.archive, delegate: ScriptedDelegate(passwords: passwords)).folder.appendingPathComponent("My Files")
        XCTAssertEqual(contents(of: folder).map(\.precomposedStringWithCanonicalMapping),
                       ["empty folder", "empty.txt", "hello.txt", "link", "run.sh", "sub", "Ünïcödé"].sorted(), label)
        XCTAssertEqual(try text(folder.appendingPathComponent("hello.txt")), "hello\n", label)
        XCTAssertEqual(try text(folder.appendingPathComponent("Ünïcödé/日本語 🌰.txt")), "unicode", label)
        XCTAssertEqual(try text(folder.appendingPathComponent("link")).count, 350_000, label)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("link").path), "sub/deep/big.txt", label)
        XCTAssertEqual(contents(of: folder.appendingPathComponent("sub")), ["deep"], "\(label): .DS_Store should be left out")
        XCTAssertEqual(contents(of: folder.appendingPathComponent("empty folder")), [], label)
        XCTAssertEqual(try permissions(folder.appendingPathComponent("run.sh")), 0o755, label)
        XCTAssertEqual(try permissions(folder.appendingPathComponent("hello.txt")), 0o644, label)
        let date = try files.attributesOfItem(atPath: folder.appendingPathComponent("hello.txt").path)[.modificationDate] as? Date
        XCTAssertEqual(try XCTUnwrap(date).timeIntervalSince1970, 1_600_000_000, accuracy: 2, label)
        try files.removeItem(at: folder.deletingLastPathComponent())
    }

    // MARK: Formats

    func testEveryFormat() throws {
        try makeSource()
        for format in ArchiveOptions.Format.allCases {
            let result = try create(format)
            XCTAssertEqual(result.archive.lastPathComponent, "Made." + format.fileExtension)
            XCTAssertEqual(contents(of: out), [result.archive.lastPathComponent], "temporary files left")
            XCTAssertEqual(result.fileCount, 6, "\(format)")
            XCTAssertEqual(result.leftOutCount, 0, "\(format)")
            XCTAssertLessThan(result.archiveBytes, 20_000, "\(format) should compress")
            XCTAssertEqual(try permissions(result.archive), 0o644, "\(format)")
            try assertRoundTrip(result, "\(format)")
            try files.removeItem(at: result.archive)
        }
    }

    func testMacOSToolsCanReadThem() throws {
        try makeSource()
        let zip = try create(.zip)
        let test = try tool("/usr/bin/unzip", ["-t", zip.archive.path])
        XCTAssertEqual(test.code, 0, test.output)
        let python = try tool("/usr/bin/python3", ["-I", "-c", "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1]); print(z.testzip()); print('\\n'.join(z.namelist()))", zip.archive.path])
        XCTAssertTrue(python.output.hasPrefix("None\n"), python.output)
        XCTAssertTrue(python.output.contains("My Files/Ünïcödé/日本語 🌰.txt"), python.output)
        for format in [ArchiveOptions.Format.tarGzip, .sevenZip] {
            let result = try create(format)
            let list = try tool("/usr/bin/bsdtar", ["-tf", result.archive.path])
            XCTAssertEqual(list.code, 0, list.output)
            XCTAssertTrue(list.output.contains("My Files/sub/deep/big.txt"), list.output)
        }
        // The owner's name and number are nobody else's business.
        let tar = out.appendingPathComponent("Made.tar.gz").path
        XCTAssertFalse(try tool("/usr/bin/bsdtar", ["-tvf", tar]).output.contains(NSUserName()))
    }

    func testCompressionLevels() throws {
        // Some of the SDK's own headers: real text, always there.
        let headers = URL(fileURLWithPath: try tool("/usr/bin/xcrun", ["--show-sdk-path"]).output.trimmingCharacters(in: .newlines) + "/usr/include/mach")
        for format in ArchiveOptions.Format.allCases {
            let sizes = try ArchiveOptions.Compression.allCases.map { compression in
                let options = ArchiveOptions(format: format, compression: compression)
                let result = try CreationTask(items: [headers], destination: out, name: "\(compression)", options: options).run()
                XCTAssertGreaterThan(try extract(result.archive).fileCount, 50, "\(format) \(compression)")
                return result.archiveBytes
            }
            XCTAssertGreaterThan(sizes[0], sizes[1], "\(format): normal should beat fast")
            XCTAssertGreaterThanOrEqual(sizes[1], sizes[2], "\(format): smallest should be at least as small")
        }
    }

    // MARK: Skipping the extra folder

    func testSkippingTheExtraFolder() throws {
        try makeSource()
        skipsSingleFolder = true
        let made = try create(.zip)
        let first = try extract(made.archive).folder
        XCTAssertEqual(first.lastPathComponent, "My Files")
        XCTAssertEqual(try text(first.appendingPathComponent("hello.txt")), "hello\n")
        XCTAssertEqual(try text(first.appendingPathComponent("link")).count, 350_000)
        XCTAssertEqual(try extract(made.archive).folder.lastPathComponent, "My Files 2")
        // Several items still get a folder, and so does a single file.
        XCTAssertEqual(try extract("basic.zip").folder.lastPathComponent, "basic")
        XCTAssertEqual(try extract("cp437.zip").folder.lastPathComponent, "cp437")
        XCTAssertFalse(contents(of: out).contains { $0.hasPrefix(".walnut") })
        XCTAssertEqual(numberedFolderName("My App.app", 2), "My App 2.app")
        XCTAssertEqual(numberedFolderName("v1.2", 2), "v1.2 2")
    }

    /// "top/up" points at the wrapper. Without one, it would point at the
    /// folder the user extracts into.
    func testKeepsTheFolderWhenALinkNeedsIt() throws {
        try write("x", to: "top/file.txt")
        try files.createSymbolicLink(atPath: source.appendingPathComponent("top/up").path, withDestinationPath: "..")
        let zip = sandbox.appendingPathComponent("up.zip")
        XCTAssertEqual(try tool("/bin/sh", ["-c", "cd '\(source.path)' && /usr/bin/zip -qry '\(zip.path)' top"]).code, 0)
        skipsSingleFolder = true
        XCTAssertEqual(try extract(zip).folder.lastPathComponent, "up")
    }

    // MARK: Passwords

    func testPasswords() throws {
        try makeSource()
        for (format, hides) in [(ArchiveOptions.Format.zip, false), (.sevenZip, false), (.sevenZip, true)] {
            for password in ["walnut", "pässwörd 🌰", "a b'\"\\$%"] {
                let label = "\(format) hides=\(hides) \(password)"
                let result = try create(format, password: password, hidesNames: hides)
                try assertRoundTrip(result, passwords: ["wrong", password], label)

                XCTAssertThrowsError(try extract(result.archive, delegate: ScriptedDelegate(passwords: ["wrong", nil])), label)
                let bytes = try Data(contentsOf: result.archive)
                XCTAssertNil(bytes.range(of: Data("walnut walnut".utf8)), label)
                XCTAssertNil(bytes.range(of: Data(password.utf8)), label)
                try files.removeItem(at: result.archive)
            }
        }
    }

    /// Stored text would be visible if encryption were silently skipped.
    func testEveryFileIsEncryptedAndNamesAreHiddenOnRequest() throws {
        try write("TOPSECRET", to: "secret-name.txt")
        func visible(_ text: String, in result: CreationResult) throws -> Bool {
            let bytes = try Data(contentsOf: result.archive)
            return bytes.range(of: Data(text.utf8)) != nil || bytes.range(of: text.data(using: .utf16LittleEndian)!) != nil
        }
        let zip = try create(.zip, name: "zip", password: "walnut")
        XCTAssertFalse(try visible("TOPSECRET", in: zip))
        let shown = try create(.sevenZip, name: "shown", password: "walnut")
        XCTAssertFalse(try visible("TOPSECRET", in: shown))
        let hidden = try create(.sevenZip, name: "hidden", password: "walnut", hidesNames: true)
        XCTAssertFalse(try visible("TOPSECRET", in: hidden))
        XCTAssertFalse(try visible("secret-name", in: hidden))
        // bsdtar can list a 7z without the password only if the names aren't encrypted.
        XCTAssertTrue(try tool("/usr/bin/bsdtar", ["-tf", hidden.archive.path]).code != 0)
    }

    func testPasswordRules() throws {
        try makeSource()
        XCTAssertThrowsError(try create(.zip, password: ""))
        XCTAssertThrowsError(try create(.tarGzip, password: "walnut"))
        XCTAssertEqual(contents(of: out), [])
    }

    // MARK: What goes in

    func testSeveralItemsWithTheSameName() throws {
        try write("one", to: "a/note.txt")
        try write("two", to: "b/Note.txt")
        let result = try create(.zip, items: ["a/note.txt", "b/Note.txt"].map { source.appendingPathComponent($0) })
        let folder = try extract(result.archive).folder
        XCTAssertEqual(contents(of: folder), ["Note 2.txt", "note.txt"])
        XCTAssertEqual(try text(folder.appendingPathComponent("Note 2.txt")), "two")
    }

    func testLinksThatWouldMakeTheArchiveUnsafeAreLeftOut() throws {
        try write("x", to: "real/file.txt")
        func link(_ path: String, to target: String) throws {
            try files.createSymbolicLink(atPath: source.appendingPathComponent(path).path, withDestinationPath: target)
        }
        try link("good", to: "real/file.txt")
        try link("absolute", to: "/etc/hosts")
        try link("outside", to: "../../elsewhere")
        try link("real/up", to: "..")
        try link("sneaky", to: "real/up/../..")     // fine as text, but leaves the archive
        mkfifo(source.appendingPathComponent("pipe").path, 0o600)
        for format in ArchiveOptions.Format.allCases {
            let result = try create(format)
            XCTAssertEqual(result.leftOutCount, 4, "\(format)")
            let folder = try extract(result.archive).folder.appendingPathComponent("My Files")
            XCTAssertEqual(contents(of: folder), ["good", "real"], "\(format)")
        }
    }

    func testNamesNeverOverwrite() throws {
        try makeSource()
        try Data("mine".utf8).write(to: out.appendingPathComponent("Made.tar.gz"))
        XCTAssertEqual(try create(.tarGzip).archive.lastPathComponent, "Made 2.tar.gz")
        XCTAssertEqual(try text(out.appendingPathComponent("Made.tar.gz")), "mine")
        XCTAssertEqual(CreationTask.suggestedName(for: [source]), "My Files")
        XCTAssertEqual(CreationTask.suggestedName(for: [source.appendingPathComponent("hello.txt")]), "hello")
        XCTAssertEqual(CreationTask.suggestedName(for: [source, source]), "Archive")
        XCTAssertEqual(CreationTask.cleanName(" ../a:b "), "-a-b")
        XCTAssertNil(CreationTask.cleanName(" .. "))
    }

    func testSavingInsideTheFolderBeingPacked() throws {
        try makeSource()
        let options = ArchiveOptions(format: .zip)
        let result = try CreationTask(items: [source], destination: source, name: "Self", options: options).run()
        XCTAssertEqual(result.fileCount, 6)
        XCTAssertFalse(contents(of: source).contains { $0.hasPrefix(".walnut") })
    }

    // MARK: Failures

    private func assertFails(_ format: ArchiveOptions.Format, limits: ExtractionLimits = ExtractionLimits(), _ check: (ExtractionError) -> Bool,
                             line: UInt = #line) {
        XCTAssertThrowsError(try create(format, limits: limits), line: line) {
            XCTAssertTrue(($0 as? ExtractionError).map(check) ?? false, "\($0)", line: line)
        }
        XCTAssertEqual(contents(of: out), [], "\(format) left files behind", line: line)
    }

    func testUnreadableFile() throws {
        try makeSource()
        chmod(source.appendingPathComponent("hello.txt").path, 0)
        defer { chmod(source.appendingPathComponent("hello.txt").path, 0o644) }
        for format in ArchiveOptions.Format.allCases {
            assertFails(format) { if case .cannotAdd("hello.txt", _) = $0 { return true } else { return false } }
        }
    }

    func testDiskFull() throws {
        try makeSource()
        var limits = ExtractionLimits()
        limits.availableBytes = { _ in 0 }
        for format in ArchiveOptions.Format.allCases { assertFails(format, limits: limits) { $0 == .diskFull } }
    }

    func testCancelPartwayAndShrinkingFile() throws {
        // Random, so that it takes a while and can't be packed in one go.
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        let big = source.appendingPathComponent("big.bin")
        var random = SystemRandomNumberGenerator()
        let block = Data((0..<1_000_000).map { _ in UInt8.random(in: 0...255, using: &random) })
        files.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        for _ in 0..<60 { handle.write(block) }
        try handle.close()

        for format in ArchiveOptions.Format.allCases {
            let box = TaskBox()
            let task = CreationTask(items: [source], destination: out, name: "Made", options: ArchiveOptions(format: format)) { progress in
                if progress.bytesWritten > 0 { box.cancel() }
            }
            box.task = task
            XCTAssertThrowsError(try task.run(), "\(format)") { XCTAssertEqual($0 as? ExtractionError, .cancelled, "\(format)") }
            XCTAssertGreaterThan(box.calls, 0, "\(format) should have been partway through")
            XCTAssertEqual(contents(of: out), [], "\(format) left files behind")

            // Cut the file short while it is being read.
            let shrinking = CreationTask(items: [source], destination: out, name: "Made", options: ArchiveOptions(format: format)) { _ in
                truncate(big.path, 1_000)
            }
            XCTAssertThrowsError(try shrinking.run(), "\(format)") {
                guard case ExtractionError.cannotAdd("big.bin", _) = $0 else { return XCTFail("\(format): \($0)") }
            }
            XCTAssertEqual(contents(of: out), [], "\(format) left files behind")
            truncate(big.path, 60_000_000)
        }
    }

    // MARK: Which files are archives

    func testDropsAreSorted() throws {
        for (name, isArchive) in ["a.zip": true, "a.RAR": true, "a.tar.gz": true, "a.part2.rar": true, "a.7z.001": true,
                                  "report.docx": false, "photo.jpg": false, "notes": true] {
            let url = sandbox.appendingPathComponent(name)
            try Data("PK\u{3}\u{4}".utf8).write(to: url)
            XCTAssertEqual(ArchiveFormat.looksLikeArchive(url), isArchive, name)
        }
        try Data("text".utf8).write(to: sandbox.appendingPathComponent("notes"))
        XCTAssertFalse(ArchiveFormat.looksLikeArchive(sandbox.appendingPathComponent("notes")))
        try files.createDirectory(at: sandbox.appendingPathComponent("folder.zip"), withIntermediateDirectories: true)
        XCTAssertFalse(ArchiveFormat.looksLikeArchive(sandbox.appendingPathComponent("folder.zip")))
    }

    /// The library can use threads, but reading must stay on one: the code
    /// that writes extracted files isn't made for more.
    func testReadingStaysOnOneThread() throws {
        final class Recorder: EntrySink {
            var threads = Set<UInt64>()
            func note() {
                var id: UInt64 = 0
                pthread_threadid_np(nil, &id)
                threads.insert(id)
            }
            func checkCancellation() throws { note() }
            func begin(_ entry: ArchiveEntry) throws -> Bool { note(); return entry.kind == .file }
            func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws { note() }
            func finishEntry() throws { note() }
            func discardEntry() throws { note() }
            func report(fractionRead: Double) { note() }
        }
        try makeSource()
        for name in ["basic.7z", "la-rar5-solid.rar", "la-rar4-compressed.rar"] {
            let recorder = Recorder()
            try SevenZipExtractor().extract(fixture(name), into: recorder) { _ in nil }
            XCTAssertEqual(recorder.threads.count, 1, name)
        }
        let recorder = Recorder()
        let made = try create(.sevenZip, password: "walnut")
        try SevenZipExtractor().extract(made.archive, into: recorder) { _ in "walnut" }
        XCTAssertEqual(recorder.threads.count, 1)

        // Big enough to be split into blocks, which 7-Zip likes to hand to several threads.
        let big = source.appendingPathComponent("big.bin")
        var random = SystemRandomNumberGenerator()
        var data = Data()
        for i in 0..<40_000 { data.append(contentsOf: String(repeating: "\(UInt32.random(in: 0..<100_000, using: &random)) line \(i) ", count: 100).utf8) }
        try data.write(to: big)
        XCTAssertGreaterThan(data.count, 60_000_000)
        let large = Recorder()
        try SevenZipExtractor().extract(try create(.sevenZip, name: "Big").archive, into: large) { _ in nil }
        XCTAssertEqual(large.threads.count, 1)
    }
}
