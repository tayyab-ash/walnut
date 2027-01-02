import XCTest
@testable import Walnut
import WalnutCore

@MainActor
final class SandboxTests: AppTestCase {
    func testRunsInTheSandbox() {
        XCTAssertNotNil(ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"])
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertTrue(home.contains("/Library/Containers/"), home)
    }

    func testAccessCheckMatchesTheSandbox() {
        XCTAssertTrue(FolderAccess.shared.canWrite(to: folder))
        XCTAssertFalse(FolderAccess.shared.canWrite(to: URL(fileURLWithPath: "/Users/Shared")))
    }

    func testQueueExtractsSeveralArchives() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        let archives = try (1...5).map { try makeZip("z\($0).zip", text: "number \($0)") }
        queue.add(archives)
        queue.add([archives[4]])   // already waiting
        XCTAssertEqual(queue.jobs.count, 5)
        XCTAssertLessThanOrEqual(queue.jobs.filter { $0.status != .waiting }.count, 2)
        try await finish(queue)
        for i in 1...5 {
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("z\(i)/a.txt"), encoding: .utf8), "number \(i)")
        }
        queue.clearFinished()
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testOneFailureDoesNotStopTheRest() async throws {
        let bad = folder.appendingPathComponent("bad.zip")
        try Data("PK\u{3}\u{4}nonsense".utf8).write(to: bad)
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.add([bad, try makeZip("good.zip")])
        try await finish(queue)
        XCTAssertEqual(queue.jobs[0].status, .failed(.damaged))
        XCTAssertNotNil(queue.jobs[1].resultItem)
    }

    func testPasswordRetryWhileOthersContinue() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.add([try lockedArchive(), try makeZip("one.zip"), try makeZip("two.zip"), try makeZip("three.zip")])
        let job = queue.jobs[0]
        try await wait { job.status == .needsPassword(previousWasWrong: false) }
        // The rest finish without waiting for the answer.
        try await wait { queue.jobs.dropFirst().allSatisfy { $0.resultItem != nil } }
        job.submit(password: "wrong")
        try await wait { job.status == .needsPassword(previousWasWrong: true) }
        job.submit(password: "walnut")
        try await finish(queue)
        let text = try String(contentsOf: XCTUnwrap(job.resultItem).appendingPathComponent("hello.txt"), encoding: .utf8)
        XCTAssertEqual(text, "Hello, Walnut!\n")
    }

    /// Proves that the embedded 7-Zip framework loads and works in the sandbox.
    func testEncryptedRar() async throws {
        let archive = folder.appendingPathComponent("locked.rar")
        let source = try XCTUnwrap(Bundle(for: AppTestCase.self).url(forResource: "locked", withExtension: "rar"))
        try FileManager.default.copyItem(at: source, to: archive)
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.add([archive])
        let job = queue.jobs[0]
        try await wait { job.status == .needsPassword(previousWasWrong: false) }
        job.submit(password: "password")
        try await finish(queue)
        let text = try String(contentsOf: XCTUnwrap(job.resultItem).appendingPathComponent("d.txt"), encoding: .utf8)
        XCTAssertEqual(text, "This is from d.txt")
    }

    func testCancelAtPasswordPromptLeavesNothing() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.add([try lockedArchive()])
        try await wait { queue.jobs[0].status == .needsPassword(previousWasWrong: false) }
        queue.jobs[0].cancel()
        try await finish(queue)
        XCTAssertEqual(queue.jobs[0].status, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["locked.zip"])
    }

    func testCancelWaitingJob() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.add([try makeZip("one.zip"), try makeZip("two.zip"), try makeZip("three.zip")])
        queue.jobs[2].cancel()
        try await finish(queue)
        XCTAssertEqual(queue.jobs[2].status, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("three").path))
    }

    // MARK: Folder permission

    private func freshDefaults() throws -> UserDefaults {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "walnut-access-test"))
        defaults.removePersistentDomain(forName: "walnut-access-test")
        return defaults
    }

    func testOneAnswerCoversArchivesAlreadyWaiting() async throws {
        let locked = URL(fileURLWithPath: "/Users/Shared")
        for answer in [nil, folder] as [URL?] {
            var questions = 0
            let access = FolderAccess(defaults: try freshDefaults()) { _, _ in
                questions += 1
                try? await Task.sleep(nanoseconds: 50_000_000)
                return answer
            }
            async let first = access.request(locked, for: .extract)
            async let second = access.request(locked, for: .extract)
            async let third = access.request(locked, for: .extract)
            let results = await [first, second, third]
            XCTAssertEqual(results, [answer, answer, answer])
            XCTAssertEqual(questions, 1, "should ask once")
            // Trying again later is a new question.
            _ = await access.request(locked, for: .extract)
            XCTAssertEqual(questions, 2)
        }
    }

    func testAllowedFolderDoesNotWaitForAnOpenQuestion() async throws {
        let access = FolderAccess(defaults: try freshDefaults()) { _, _ in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            return nil
        }
        async let blocked = access.request(URL(fileURLWithPath: "/Users/Shared"), for: .extract)
        try await Task.sleep(nanoseconds: 100_000_000)
        let start = Date()
        let allowed = await access.request(folder, for: .extract)
        XCTAssertEqual(allowed, folder)
        XCTAssertLessThan(-start.timeIntervalSinceNow, 0.5)
        _ = await blocked
    }

    func testMissingDestinationSaysSo() async throws {
        var settings = ExtractionSettings()
        settings.fixedFolder = folder.appendingPathComponent("gone")
        let queue = JobQueue(settings: { settings })
        queue.add([try makeZip("one.zip")])
        try await finish(queue)
        XCTAssertEqual(queue.jobs[0].status, .failed(.destinationMissing(name: "gone")))
    }

    // MARK: When everything is done

    func testSoundAndQuit() async throws {
        var settings = ExtractionSettings()
        settings.playsSound = true
        var sounds = 0, quits = 0
        let queue = JobQueue(settings: { settings })
        queue.wasStartedFromFinder = true
        queue.playSound = { sounds += 1 }
        queue.quit = { quits += 1 }
        var hidden: [Bool] = []
        queue.hide = { hidden.append($0) }
        queue.hasOtherWindows = { false }
        queue.add([try makeZip("one.zip"), try makeZip("two.zip"), try makeZip("three.zip")])
        try await wait { quits == 1 }
        XCTAssertEqual(sounds, 1, "one sound for the whole batch")
        XCTAssertEqual(hidden, [true], "the window goes before the sound is over")
        XCTAssertFalse(queue.keepsMacAwake)

        // A failure stays on screen.
        let bad = folder.appendingPathComponent("bad.zip")
        try Data("PK\u{3}\u{4}nonsense".utf8).write(to: bad)
        queue.add([bad])
        try await finish(queue)
        try await Task.sleep(nanoseconds: 1_600_000_000)
        XCTAssertEqual(quits, 1)
        XCTAssertEqual(sounds, 2)
    }

    private func finderQueue(_ quits: @escaping () -> Void) -> JobQueue {
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.wasStartedFromFinder = true
        queue.quit = quits
        queue.hasOtherWindows = { false }
        return queue
    }

    func testClosesByItselfAfterAJobFromFinder() async throws {
        var quits = 0
        let opened = finderQueue { quits += 1 }
        opened.add([try makeZip("one.zip")])
        try await wait { quits == 1 }

        let created = finderQueue { quits += 1 }
        created.compress([folder.appendingPathComponent("one.zip")])
        XCTAssertEqual(quits, 1, "not while the New Archive window is open")
        created.create(NewArchive(items: [folder.appendingPathComponent("one.zip")], name: "New", folder: folder, options: ArchiveOptions(format: .zip)))
        created.draft = nil
        created.draftClosed()
        XCTAssertEqual(quits, 1, "not while working")
        try await wait { quits == 2 }

        // Cancelling the New Archive window leaves nothing to do.
        let cancelled = finderQueue { quits += 1 }
        cancelled.compress([folder])
        cancelled.draft = nil
        cancelled.draftClosed()
        XCTAssertEqual(quits, 3)
    }

    func testKeepOpenSetting() async throws {
        var settings = ExtractionSettings()
        settings.staysOpen = true
        var quits = 0
        let queue = JobQueue(settings: { settings })
        queue.wasStartedFromFinder = true
        queue.quit = { quits += 1 }
        queue.hasOtherWindows = { false }
        queue.add([try makeZip("one.zip")])
        try await finish(queue)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        queue.clearFinished()
        queue.draftClosed()
        XCTAssertEqual(quits, 0)
    }

    func testStaysOpenWhenThereIsSomethingToReadOrDo() async throws {
        var quits = 0
        let bad = folder.appendingPathComponent("bad.zip")
        try Data("PK\u{3}\u{4}nonsense".utf8).write(to: bad)
        let failed = finderQueue { quits += 1 }
        failed.add([bad])
        try await finish(failed)
        let locked = finderQueue { quits += 1 }
        locked.add([try lockedArchive()])
        try await wait { locked.jobs[0].needsAnswer }
        let used = finderQueue { quits += 1 }
        used.userTookOver()
        used.add([try makeZip("two.zip")])
        let settingsOpen = finderQueue { quits += 1 }
        settingsOpen.hasOtherWindows = { true }
        settingsOpen.add([try makeZip("three.zip")])
        try await finish(used)
        try await finish(settingsOpen)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(quits, 0)

        // Removing the last item doesn't leave an empty window.
        failed.remove(failed.jobs[0])
        XCTAssertEqual(quits, 1)
        used.clearFinished()
        XCTAssertEqual(quits, 1, "the user opened this one, so it stays")
        // Cancelling the password closes it too.
        locked.jobs[0].cancel()
        try await wait { quits == 2 }
    }

    func testKeepsTheMacAwakeOnlyWhileWorking() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.add([try lockedArchive()])
        try await wait { queue.jobs[0].needsAnswer }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(queue.keepsMacAwake, "waiting for a password isn't work")
        queue.jobs[0].cancel()
        let big = folder.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: big.path, contents: Data((0..<30_000_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 11) }))
        queue.create(NewArchive(items: [big], name: "Big", folder: folder, options: ArchiveOptions(format: .sevenZip)))
        try await wait { queue.keepsMacAwake }
        queue.cancelAll()
        try await finish(queue)
        try await wait { !queue.keepsMacAwake }
    }

    func testSkippingTheExtraFolderThroughSettings() async throws {
        var settings = ExtractionSettings()
        settings.skipsSingleFolder = true
        let queue = JobQueue(settings: { settings })
        queue.add([try makeZip("download.zip", file: "Photos/a.txt")])
        try await finish(queue)
        XCTAssertEqual(queue.jobs[0].resultItem?.lastPathComponent, "Photos")
    }

    func testFixedDestination() async throws {
        var settings = ExtractionSettings()
        settings.fixedFolder = folder.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: settings.fixedFolder!, withIntermediateDirectories: true)
        let queue = JobQueue(settings: { settings })
        queue.add([try makeZip("one.zip")])
        try await finish(queue)
        XCTAssertEqual(queue.jobs[0].resultItem?.deletingLastPathComponent().lastPathComponent, "elsewhere")
    }

    /// The sandbox won't let us write the mark ourselves, so this also checks
    /// the fallback that copies it. macOS replaces the name and time.
    func testQuarantineInsideTheSandbox() async throws {
        let archive = try makeZip("q.zip")
        var url = archive
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        try url.setResourceValues(values)
        XCTAssertEqual(setxattr(archive.path, "walnut.other", "x", 1, 0, 0), 0)
        let original = try XCTUnwrap(quarantine(archive)).split(separator: ";", omittingEmptySubsequences: false)
        XCTAssertEqual((Int(original[0], radix: 16) ?? 0) & 1, 1, "the sample should count as downloaded")

        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.add([archive])
        try await finish(queue)
        let result = try XCTUnwrap(queue.jobs[0].resultItem, "\(queue.jobs[0].status)")
        for item in [result, result.appendingPathComponent("a.txt")] {
            let copy = try XCTUnwrap(quarantine(item), item.lastPathComponent).split(separator: ";", omittingEmptySubsequences: false)
            XCTAssertEqual((Int(copy[0], radix: 16) ?? 0) & 1, 1, "download flag lost on \(item.lastPathComponent)")
            XCTAssertEqual(copy.last, original.last, "event ID lost on \(item.lastPathComponent)")
            XCTAssertLessThan(getxattr(item.path, "walnut.other", nil, 0, 0, 0), 0, "copied an unrelated attribute")
        }
    }
}
