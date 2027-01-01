import XCTest
@testable import WalnutCore

/// Answers the extractor's questions from a script.
final class ScriptedDelegate: ExtractionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [String?]
    private let allowLargeOutput: Bool
    private var _wrongFlags: [Bool] = []
    private var _questions: [LargeOutput] = []
    private var _progress: [ExtractionProgress] = []
    var onProgress: ((ExtractionProgress) -> Void)?
    var onLargeOutput: (() -> Void)?

    /// The `previousWasWrong` value of each password request.
    var wrongFlags: [Bool] { lock.withLock { _wrongFlags } }
    var questions: [LargeOutput] { lock.withLock { _questions } }
    var progress: [ExtractionProgress] { lock.withLock { _progress } }

    init(passwords: [String?] = [], allowLargeOutput: Bool = true) {
        self.passwords = passwords
        self.allowLargeOutput = allowLargeOutput
    }

    func extractionDidProgress(_ progress: ExtractionProgress) {
        lock.withLock { _progress.append(progress) }
        onProgress?(progress)
    }

    func extractionNeedsPassword(previousWasWrong: Bool) -> String? {
        lock.withLock {
            _wrongFlags.append(previousWasWrong)
            return passwords.isEmpty ? nil : passwords.removeFirst()
        }
    }

    func extractionShouldContinue(_ output: LargeOutput) -> Bool {
        lock.withLock { _questions.append(output) }
        onLargeOutput?()
        return allowLargeOutput
    }
}

class ExtractionTestCase: XCTestCase {
    /// Holds `out`, the destination. Anything else appearing here escaped.
    var sandbox: URL!
    /// Which decoders to use. Tests can narrow this down to one.
    var skipsSingleFolder = false
    var extractors: [ArchiveExtractor] = [LibarchiveExtractor(), SevenZipExtractor()]
    var out: URL { sandbox.appendingPathComponent("out") }

    override func setUpWithError() throws {
        // Set WALNUT_TEST_DIR to run on another disk, such as a USB stick.
        let base = ProcessInfo.processInfo.environment["WALNUT_TEST_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        sandbox = base.appendingPathComponent("walnut-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: sandbox)
    }

    func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil), "missing fixture \(name)")
    }

    @discardableResult
    func extract(
        _ name: String, delegate: ScriptedDelegate = ScriptedDelegate(), limits: ExtractionLimits = ExtractionLimits()
    ) throws -> ExtractionResult {
        try extract(fixture(name), delegate: delegate, limits: limits)
    }

    func extract(
        _ url: URL, delegate: ScriptedDelegate = ScriptedDelegate(), limits: ExtractionLimits = ExtractionLimits()
    ) throws -> ExtractionResult {
        try ExtractionTask(archive: url, destination: out, delegate: delegate, limits: limits, skipsSingleFolder: skipsSingleFolder, extractors: extractors).run()
    }

    /// Checks the error, and that nothing was left behind or written elsewhere.
    func assertFails(
        _ name: String, _ expected: ExtractionError, delegate: ScriptedDelegate = ScriptedDelegate(),
        limits: ExtractionLimits = ExtractionLimits(), file: StaticString = #filePath, line: UInt = #line
    ) {
        assertFails(name, delegate: delegate, limits: limits, file: file, line: line) {
            XCTAssertEqual($0, expected, name, file: file, line: line)
        }
    }

    func assertUnsafe(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        assertFails(name, file: file, line: line) {
            guard case .unsafePath = $0 else { return XCTFail("\(name): expected unsafePath, got \($0)", file: file, line: line) }
        }
    }

    func assertUnsupportedFeature(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        assertFails(name, file: file, line: line) {
            guard case .unsupportedFeature = $0 else {
                return XCTFail("\(name): expected unsupportedFeature, got \($0)", file: file, line: line)
            }
        }
    }

    private func assertFails(
        _ name: String, delegate: ScriptedDelegate = ScriptedDelegate(), limits: ExtractionLimits = ExtractionLimits(),
        file: StaticString, line: UInt, check: (ExtractionError) -> Void
    ) {
        do {
            let result = try extract(name, delegate: delegate, limits: limits)
            XCTFail("\(name): expected an error, got \(result)", file: file, line: line)
        } catch let error as ExtractionError {
            check(error)
        } catch {
            XCTFail("\(name): unexpected \(error)", file: file, line: line)
        }
        XCTAssertEqual(contents(of: out), [], "\(name) left files behind", file: file, line: line)
        XCTAssertEqual(contents(of: sandbox), ["out"], "\(name) wrote outside", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/walnut-evil.txt"), file: file, line: line)
    }

    /// Names in a folder, hidden ones included.
    func contents(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    func permissions(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    /// The tree that make-fixtures.py puts in every "basic" archive.
    func assertBasicTree(_ result: ExtractionResult, file: StaticString = #filePath, line: UInt = #line) throws {
        let folder = result.folder
        XCTAssertEqual(try text(folder.appendingPathComponent("hello.txt")), "Hello, Walnut!\n", file: file, line: line)
        let data = try Data(contentsOf: folder.appendingPathComponent("folder/data.bin"))
        XCTAssertEqual(data.count, 76_000, file: file, line: line)
        XCTAssertEqual(data.suffix(7), Data("walnut ".utf8), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("folder/empty.txt")).count, 0, file: file, line: line)
        XCTAssertEqual(try text(folder.appendingPathComponent("Ünïcödé/日本語 🌰.txt")), "unicode\n", file: file, line: line)
        XCTAssertEqual(result.fileCount, 5, file: file, line: line)
        XCTAssertEqual(contents(of: folder).count, 4, file: file, line: line)
        XCTAssertEqual(contents(of: out), [folder.lastPathComponent], "temporary files left", file: file, line: line)
    }
}
