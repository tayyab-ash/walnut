import XCTest
@testable import WalnutCore

/// Listing an archive, and taking out only some of it.
final class BrowseTests: ExtractionTestCase {
    private func list(_ url: URL, delegate: ScriptedDelegate = ScriptedDelegate()) throws -> ArchiveCatalog {
        try ListingTask(archive: url, delegate: delegate).run()
    }

    private func list(_ name: String, delegate: ScriptedDelegate = ScriptedDelegate()) throws -> ArchiveCatalog {
        try list(fixture(name), delegate: delegate)
    }

    private func node(_ path: String, in catalog: ArchiveCatalog, file: StaticString = #filePath, line: UInt = #line) throws -> ArchiveNode {
        let wanted = path.precomposedStringWithCanonicalMapping
        return try XCTUnwrap(
            catalog.root.descendants.first { $0.path.joined(separator: "/").precomposedStringWithCanonicalMapping == wanted },
            "no \(path) in \(catalog.root.descendants.map { $0.path.joined(separator: "/") })", file: file, line: line)
    }

    @discardableResult
    private func take(
        _ paths: [String], from catalog: ArchiveCatalog, to folder: URL? = nil,
        delegate: ScriptedDelegate = ScriptedDelegate(), limits: ExtractionLimits = ExtractionLimits()
    ) throws -> SelectionResult {
        let selection = ArchiveSelection(try paths.map { try node($0, in: catalog) }, from: catalog)
        return try ExtractionTask(archive: catalog.archive, destination: folder ?? out, delegate: delegate, limits: limits).run(selection)
    }

    private func assertError(_ expected: ExtractionError, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) { XCTAssertEqual($0 as? ExtractionError, expected, file: file, line: line) }
        XCTAssertEqual(contents(of: out), [], "left files behind", file: file, line: line)
    }

    // MARK: Listing

    func testEveryFormatShowsTheSameTree() throws {
        for name in ["basic.zip", "basic.7z", "basic.iso", "basic.tar", "basic.tar.gz", "enc-basic.7z", "aes256.zip"] {
            let delegate = ScriptedDelegate()
            let catalog = try list(name, delegate: delegate)
            XCTAssertEqual(delegate.wrongFlags, [], "\(name) asked for a password just to show names")
            XCTAssertEqual(catalog.root.children.count, 4, name)
            XCTAssertEqual(try node("folder/data.bin", in: catalog).size, 76_000, name)
            XCTAssertEqual(try node("folder", in: catalog).size, 76_000, name)
            XCTAssertEqual(try node("folder", in: catalog).kind, .folder, name)
            XCTAssertEqual(try node("folder/empty.txt", in: catalog).size, 0, name)
            XCTAssertEqual(try node("hello.txt", in: catalog).size, 15, name)
            XCTAssertNotNil(try node("hello.txt", in: catalog).modified, name)
            XCTAssertEqual(try node("Ünïcödé/日本語 🌰.txt", in: catalog).kind, .file, name)
            XCTAssertEqual(try node("hello.txt", in: catalog).isEncrypted, name.contains("enc") || name.contains("aes"), name)
        }
    }

    func testHiddenNamesNeedThePassword() throws {
        for (name, password) in [("enc-names.7z", "walnut"), ("la-rar5-encrypted-names.rar", "password"), ("la-rar4-encrypted-names.rar", "password")] {
            let delegate = ScriptedDelegate(passwords: ["nope", password])
            XCTAssertGreaterThan(try list(name, delegate: delegate).itemCount, 0, name)
            XCTAssertEqual(delegate.wrongFlags, [false, true], name)
            assertError(.cancelled) { _ = try self.list(name) }
        }
    }

    func testAttacksCannotBeBrowsed() throws {
        for name in ["traversal.zip", "traversal.tar", "traversal.rar", "absolute.zip", "absolute.tar.gz", "windows-absolute.zip", "inner-traversal.zip", "enc-traversal.7z", "hardlink-escape.tar", "hardlink-absolute.tar"] {
            XCTAssertThrowsError(try list(name), name) {
                guard case .unsafePath = $0 as? ExtractionError else { return XCTFail("\(name): \($0)") }
            }
        }
    }

    func testBadArchives() throws {
        for (name, expected) in [("garbage.zip", ExtractionError.damaged), ("truncated.zip", .damaged), ("truncated.7z", .damaged),
                                 ("truncated.tar.gz", .damaged), ("plain.txt", .unsupportedFormat), ("la-rar5-volume.rar", .splitArchive)] {
            assertError(expected) { _ = try self.list(name) }
        }
        assertError(.archiveMissing) { _ = try self.list(self.sandbox.appendingPathComponent("gone.zip")) }
        assertError(.tooManyItems) { _ = try ListingTask(archive: self.fixture("basic.zip"), delegate: nil, maxItems: 3).run() }
        let task = ListingTask(archive: try fixture("basic.tar.gz"), delegate: nil)
        task.cancel()
        assertError(.cancelled) { _ = try task.run() }
    }

    // MARK: Taking items out

    /// For every sample that extracts: each item taken out by itself must be
    /// exactly what a full extraction gives.
    func testEveryItemMatchesAFullExtraction() throws {
        let folder = try fixture("basic.zip").deletingLastPathComponent()
        var archives = 0, items = 0
        for name in contents(of: folder) where name != "plain.txt" && !name.contains("bomb") {
            let special = ["enc-two-passwords.7z": ["first", "second", "first"], "enc-unicode-password.7z": ["pässwörd 🌰"],
                           "la-rar4-encrypted.rar": ["password", "password2", "password"], "la-rar5-encrypted.rar": ["password", "password2", "password"]]
            let passwords: [String?] = special[name] ?? Array(repeating: name.hasPrefix("la-") ? "password" : "walnut", count: 3)
            let whole = sandbox.appendingPathComponent("whole-\(name)")
            try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: true)
            let full: ExtractionResult
            do {
                // Tasks don't keep their delegate, so someone else has to.
                let delegate = ScriptedDelegate(passwords: passwords)
                full = try withExtendedLifetime(delegate) { try ExtractionTask(archive: fixture(name), destination: whole, delegate: delegate).run() }
            } catch {
                // These are broken or attacks. Anything else would be a hole in this test.
                let reason = ["corrupt", "truncated", "escape", "traversal", "absolute", "bad-", "garbage", "volume", "long-name", "file-as-folder", "symlink-through", "chain", "loop", "via-symlink",
                              "la-7z"]   // nobody knows their passwords
                   .contains { name.contains($0) }
                XCTAssertTrue(reason, "\(name) didn’t extract: \(error)")
                continue
            }
            let catalog = try list(name, delegate: ScriptedDelegate(passwords: passwords))
            archives += 1
            // Two entries with one name can't be told apart afterwards.
            guard full.renamedCount == 0 else { continue }

            XCTAssertEqual(
                Set(catalog.root.descendants.filter { $0.kind != .special }.map { $0.path.joined(separator: "/").asFileName }),
                Set(try FileManager.default.subpathsOfDirectory(atPath: full.folder.path).map(\.asFileName)), name)

            for item in catalog.root.descendants where item.kind == .file || item.kind == .folder {
                let place = sandbox.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                let delegate = ScriptedDelegate(passwords: passwords)
                let result = try withExtendedLifetime(delegate) {
                    try ExtractionTask(archive: fixture(name), destination: place, delegate: delegate).run(ArchiveSelection([item], from: catalog))
                }
                let path = item.path.joined(separator: "/")
                let saved = try XCTUnwrap(result.items[0], "\(name): \(path)")
                XCTAssertEqual(contents(of: place), [item.name.asFileName], "\(name): \(path)")
                let original = full.folder.appendingPathComponent(path)
                XCTAssertEqual(try permissions(saved), try permissions(original), "\(name): \(path)")
                if result.leftOutCount == 0 {
                    XCTAssertTrue(FileManager.default.contentsEqual(atPath: saved.path, andPath: original.path), "\(name): \(path)")
                }
                if item.kind == .file { XCTAssertEqual(item.size, Int64(try Data(contentsOf: saved).count), "\(name): \(path)") }
                try FileManager.default.removeItem(at: place)
                items += 1
            }
        }
        XCTAssertGreaterThan(archives, 30)
        XCTAssertGreaterThan(items, 120)
    }

    func testSeveralAtOnce() throws {
        for name in ["basic.zip", "basic.7z", "basic.iso", "basic.tar.gz"] {
            let result = try take(["folder", "hello.txt", "folder/data.bin"], from: list(name))
            // data.bin came along with its folder.
            XCTAssertEqual(result.items.map { $0?.lastPathComponent }, ["folder", "hello.txt"], name)
            XCTAssertEqual(contents(of: out), ["folder", "hello.txt"], name)
            XCTAssertEqual(contents(of: out.appendingPathComponent("folder")), ["data.bin", "empty.txt"], name)
            XCTAssertEqual(result.fileCount, 3, name)
            for item in contents(of: out) { try FileManager.default.removeItem(at: out.appendingPathComponent(item)) }
        }
    }

    func testNothingIsReplaced() throws {
        try "mine".write(to: out.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: out.appendingPathComponent("folder"), withIntermediateDirectories: true)
        let result = try take(["hello.txt", "folder"], from: list("basic.zip"))
        XCTAssertEqual(result.items.map { $0?.lastPathComponent }, ["hello 2.txt", "folder 2"])
        XCTAssertEqual(try text(out.appendingPathComponent("hello.txt")), "mine")
        XCTAssertEqual(contents(of: out.appendingPathComponent("folder")), [])
    }

    func testSameNameFromDifferentFolders() throws {
        let source = sandbox.appendingPathComponent("source")
        for (folder, text) in [("a", "first"), ("b", "second")] {
            let inner = source.appendingPathComponent(folder).appendingPathComponent("docs")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try text.write(to: inner.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        }
        for format in ArchiveOptions.Format.allCases {
            let archive = try CreationTask(items: [source], destination: sandbox, name: "made", options: ArchiveOptions(format: format), limits: ExtractionLimits()) { _ in }.run().archive
            let catalog = try list(archive)
            let result = try take(["source/a/docs", "source/b/docs", "source/a/docs/note.txt"], from: catalog)
            XCTAssertEqual(result.items.count, 2)
            XCTAssertEqual(contents(of: out), ["docs", "docs 2"])
            XCTAssertEqual(try text(out.appendingPathComponent("docs/note.txt")), "first")
            XCTAssertEqual(try text(out.appendingPathComponent("docs 2/note.txt")), "second", "merged into one folder")
            for item in contents(of: out) { try FileManager.default.removeItem(at: out.appendingPathComponent(item)) }
        }
    }

    func testDuplicateNamesStaySeparate() throws {
        let catalog = try list("same-names.zip")
        XCTAssertEqual(catalog.root.children.map(\.name), ["Read.txt", "read.txt", "Read.txt"])
        let result = try ExtractionTask(archive: catalog.archive, destination: out, delegate: nil)
            .run(ArchiveSelection([catalog.root.children[2]], from: catalog))
        XCTAssertEqual(result.byteCount, 5, "took the other one with that name")
    }

    func testHardLinkBringsItsContents() throws {
        for (name, link) in [("hardlink-ok.tar", "b.txt"), ("la-rar5-hardlink.rar", "hardlink.txt")] {
            let result = try take([link], from: list(name))
            XCTAssertEqual(contents(of: out), [link], name)
            XCTAssertGreaterThan(try Data(contentsOf: XCTUnwrap(result.items[0])).count, 0, name)
            try FileManager.default.removeItem(at: out.appendingPathComponent(link))
        }
    }

    /// Next to other files, a link could lead to something of the user's.
    func testLinksNeverLeadOutOfTheirItem() throws {
        let catalog = try list("symlink-ok.zip")
        XCTAssertEqual(try node("link", in: catalog).kind, .link)
        assertError(.linkLeadsAway(name: "link")) { try self.take(["link"], from: catalog) }

        let result = try take(["real"], from: catalog)   // has "up -> ../real"
        XCTAssertEqual(result.leftOutCount, 1)
        XCTAssertEqual(contents(of: out.appendingPathComponent("real")), ["file.txt"])
        try FileManager.default.removeItem(at: out.appendingPathComponent("real"))

        for name in ["symlink-escape.zip", "symlink-escape.tar", "symlink-absolute.zip", "symlink-chain.zip", "enc-symlink-escape.7z"] {
            let catalog = try list(name)
            for item in catalog.root.children {
                let delegate = ScriptedDelegate(passwords: ["walnut"])
                let result = withExtendedLifetime(delegate) {
                    try? ExtractionTask(archive: catalog.archive, destination: out, delegate: delegate).run(ArchiveSelection([item], from: catalog))
                }
                if item.kind == .link { XCTAssertNil(result, name) }
            }
            for path in try FileManager.default.subpathsOfDirectory(atPath: out.path) {
                XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: out.appendingPathComponent(path).path), "\(name): \(path)")
            }
            for item in contents(of: out) { try FileManager.default.removeItem(at: out.appendingPathComponent(item)) }
        }
        XCTAssertEqual(contents(of: sandbox), ["out"])
    }

    func testLinksInsideAFolderSurvive() throws {
        let app = sandbox.appendingPathComponent("My.app/Versions/A")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try "code".write(to: app.appendingPathComponent("main"), atomically: true, encoding: .utf8)
        let top = sandbox.appendingPathComponent("My.app")
        try FileManager.default.createSymbolicLink(atPath: top.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        try FileManager.default.createSymbolicLink(atPath: top.appendingPathComponent("main").path, withDestinationPath: "Versions/Current/main")
        for format in ArchiveOptions.Format.allCases {
            let archive = try CreationTask(items: [top], destination: sandbox, name: "app", options: ArchiveOptions(format: format), limits: ExtractionLimits()) { _ in }.run().archive
            let result = try take(["My.app"], from: list(archive))
            XCTAssertEqual(result.leftOutCount, 0, "\(format)")
            XCTAssertEqual(try text(out.appendingPathComponent("My.app/main")), "code", "\(format)")
            try FileManager.default.removeItem(at: out.appendingPathComponent("My.app"))
        }
    }

    func testPasswords() throws {
        for (name, file, password) in [("aes256.zip", "hello.txt", "walnut"), ("enc-basic.7z", "hello.txt", "walnut"), ("la-rar5-encrypted.rar", "b.txt", "password")] {
            let catalog = try list(name)
            let delegate = ScriptedDelegate(passwords: ["nope", password])
            XCTAssertEqual(try take([file], from: catalog, delegate: delegate).fileCount, 1, name)
            XCTAssertEqual(delegate.wrongFlags, [false, true], name)
            try FileManager.default.removeItem(at: out.appendingPathComponent(file))
            assertError(.cancelled) { try self.take([file], from: catalog) }
        }
    }

    func testDamageStopsIt() throws {
        for name in ["corrupt.zip", "corrupt.7z", "corrupt.rar"] {
            let catalog = try list(name)
            XCTAssertThrowsError(try take(catalog.root.children.map(\.name), from: catalog), name)
            XCTAssertEqual(contents(of: out), [], name)
        }
    }

    func testBombsAskFirst() throws {
        let catalog = try list("bomb.zip")
        var limits = ExtractionLimits()
        limits.askAboveBytes = 1 << 20
        let delegate = ScriptedDelegate(allowLargeOutput: false)
        assertError(.cancelled) { try self.take([catalog.root.children[0].name], from: catalog, delegate: delegate, limits: limits) }
        XCTAssertEqual(delegate.questions.count, 1)
        limits.availableBytes = { _ in 1 << 20 }
        assertError(.diskFull) { try self.take([catalog.root.children[0].name], from: catalog, limits: limits) }
    }

    func testChangedArchiveIsRefused() throws {
        let copy = sandbox.appendingPathComponent("copy.zip")
        try FileManager.default.copyItem(at: fixture("basic.zip"), to: copy)
        let catalog = try list(copy)
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: fixture("same-names.zip"), to: copy)
        assertError(.archiveChanged) { try self.take(["hello.txt"], from: catalog) }
    }

    func testQuarantineStaysOnSingleFiles() throws {
        let archive = sandbox.appendingPathComponent("marked.zip")
        try FileManager.default.copyItem(at: fixture("basic.zip"), to: archive)
        let value = "0083;65000000;Safari;11111111-2222-3333-4444-555555555555"
        XCTAssertEqual(setxattr(archive.path, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0)
        let result = try take(["run.sh", "folder", "folder/data.bin"], from: list(archive))
        for item in result.items.compactMap({ $0 }) + [out.appendingPathComponent("folder/data.bin")] {
            XCTAssertGreaterThan(getxattr(item.path, "com.apple.quarantine", nil, 0, 0, 0), 0, item.lastPathComponent)
        }
    }

    /// One file near the end of a 7z with many blocks shouldn't cost a full read.
    func testLargeListsAreFast() throws {
        let source = sandbox.appendingPathComponent("many")
        for folder in 0..<20 {
            let inner = source.appendingPathComponent("f\(folder)")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            for file in 0..<250 { try Data("\(folder)-\(file)".utf8).write(to: inner.appendingPathComponent("\(file).txt")) }
        }
        for format in ArchiveOptions.Format.allCases {
            let archive = try CreationTask(items: [source], destination: sandbox, name: "many", options: ArchiveOptions(format: format), limits: ExtractionLimits()) { _ in }.run().archive
            let start = Date()
            let catalog = try list(archive)
            XCTAssertEqual(catalog.root.descendants.filter { $0.kind == .file }.count, 5000, "\(format)")
            _ = try take(["many/f19/249.txt"], from: catalog)
            XCTAssertEqual(try text(out.appendingPathComponent("249.txt")), "19-249", "\(format)")
            XCTAssertLessThan(Date().timeIntervalSince(start), 2, "\(format)")
            try FileManager.default.removeItem(at: out.appendingPathComponent("249.txt"))
        }
    }

    // MARK: Waiting for a drop

    func testHoldingFolder() throws {
        // Another disk, to check copying too.
        let image = sandbox.appendingPathComponent("disk.dmg"), disk = sandbox.appendingPathComponent("disk")
        func run(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "\(arguments)")
        }
        try run("create", "-size", "20m", "-fs", "APFS", "-volname", "Walnut test", image.path)
        try run("attach", image.path, "-mountpoint", disk.path, "-nobrowse")
        defer { try? run("detach", disk.path, "-force") }

        let archive = sandbox.appendingPathComponent("marked.zip")
        try FileManager.default.copyItem(at: fixture("basic.zip"), to: archive)
        let value = "0083;65000000;Safari;11111111-2222-3333-4444-555555555555"
        XCTAssertEqual(setxattr(archive.path, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0)
        let catalog = try list(archive)

        for place in [out, disk] {
            let holding = try HoldingFolder(in: out)
            let result = try take(["run.sh", "folder"], from: catalog, to: holding.url)
            try "mine".write(to: place.appendingPathComponent("run.sh"), atomically: true, encoding: .utf8)
            let file = try holding.move(XCTUnwrap(result.items[0]), to: place.appendingPathComponent("run.sh"))
            let folder = try holding.move(XCTUnwrap(result.items[1]), to: place.appendingPathComponent("folder"))
            holding.discard()

            XCTAssertEqual(file.lastPathComponent, "run 2.sh")
            XCTAssertEqual(try text(place.appendingPathComponent("run.sh")), "mine")
            XCTAssertEqual(contents(of: folder), ["data.bin", "empty.txt"])
            XCTAssertEqual(try permissions(file) & 0o111, 0o111)
            for item in [file, folder, folder.appendingPathComponent("data.bin")] {
                XCTAssertGreaterThan(getxattr(item.path, "com.apple.quarantine", nil, 0, 0, 0), 0, item.path)
            }
            XCTAssertEqual(contents(of: place).filter { !$0.hasPrefix(".fseventsd") && !$0.hasPrefix(".Trashes") }, ["folder", "run 2.sh", "run.sh"])
        }
        XCTAssertThrowsError(try HoldingFolder(in: sandbox.appendingPathComponent("nowhere")))
        let elsewhere = try HoldingFolder(beside: sandbox.appendingPathComponent("nowhere/x"), otherwise: out)
        XCTAssertEqual(elsewhere.url.deletingLastPathComponent().path, out.path)
        elsewhere.discard()
    }
}
