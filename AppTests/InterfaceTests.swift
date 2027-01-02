import SwiftUI
import XCTest
@testable import Walnut
import WalnutCore

/// Hosts the real views and reads them through the accessibility tree, which
/// is what VoiceOver does. Also saves snapshots for a person to look at.
@MainActor
final class InterfaceTests: AppTestCase {
    private var window: NSWindow!

    private func show(_ view: some View, width: CGFloat = 460, height: CGFloat = 380) async throws {
        // VoiceOver sets this; SwiftUI builds no accessibility tree without it.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        try await settle()
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 400_000_000) }

    override func tearDown() async throws {
        window?.close()
        window = nil
        try await super.tearDown()
    }

    private struct Element {
        let object: NSObject
        let role: String
        let text: String
    }

    private func elements() -> [Element] {
        var found: [Element] = []
        var seen = Set<ObjectIdentifier>()
        func walk(_ object: Any, _ depth: Int) {
            guard depth < 60, let object = object as? NSObject, seen.insert(ObjectIdentifier(object)).inserted else { return }
            let element = object as AnyObject
            let role = element.accessibilityRole?()?.rawValue ?? ""
            // By selector, because Swift sees several methods with this name.
            let getValue = NSSelectorFromString("accessibilityValue")
            let value = object.responds(to: getValue) ? object.perform(getValue)?.takeUnretainedValue() as? String : nil
            let parts = [element.accessibilityLabel?(), element.accessibilityTitle?(), value]
            found.append(Element(object: object, role: role, text: parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " | ")))
            (element.accessibilityChildren?() ?? []).forEach { walk($0, depth + 1) }
            // Lists hand out their rows through stand-ins; go to the views themselves.
            (object as? NSView)?.subviews.forEach { walk($0, depth + 1) }
        }
        walk(window.contentView!, 0)
        return found
    }

    private func describe() -> String {
        elements().filter { !$0.text.isEmpty }.map { "\($0.role): \($0.text)" }.joined(separator: "\n")
    }

    private func assertShows(_ text: String, role: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(elements().contains { $0.text.contains(text) && (role == nil || $0.role == role) },
                      "“\(text)” not found in:\n\(describe())", file: file, line: line)
    }

    private func assertNothingIsCutOff(file: StaticString = #filePath, line: UInt = #line) {
        let inside = window.frame.insetBy(dx: 12, dy: 0)
        var checked = 0
        for element in elements() where !element.text.isEmpty && ["AXStaticText", "AXCheckBox", "AXRadioButton", "AXButton"].contains(element.role) {
            guard let frame = (element.object as AnyObject).accessibilityFrame?(), frame.width > 0 else { continue }
            checked += 1
            XCTAssertTrue(frame.minX >= inside.minX && frame.maxX <= inside.maxX, "“\(element.text)” goes past the edge: \(frame) in \(window.frame)", file: file, line: line)
        }
        XCTAssertGreaterThan(checked, 3, file: file, line: line)
    }

    private func isEnabled(_ label: String) -> Bool {
        let button = elements().first { $0.role == "AXButton" && $0.text.contains(label) }
        return (button?.object as AnyObject?)?.isAccessibilityEnabled?() ?? false
    }

    private func press(_ label: String, role: String = "AXButton", file: StaticString = #filePath, line: UInt = #line) async throws {
        let button = elements().first { $0.role == role && $0.text.contains(label) }
        let object = try XCTUnwrap(button, "no button “\(label)” in:\n\(describe())", file: file, line: line).object as AnyObject
        let handled = object.accessibilityPerformPress?()
        // Segmented controls switch but report false. Callers check the result.
        if role != "AXRadioButton" { XCTAssertEqual(handled, true, file: file, line: line) }
        try await settle()
    }

    /// Types into the focused field, which must be a password field. Anything
    /// else would show the password on screen.
    private func typePassword(_ text: String, notIn previous: NSResponder? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait(until: { self.fieldWithFocus is NSSecureTextField && self.fieldWithFocus !== previous }, file: file, line: line)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView, file: file, line: line)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
    }

    private var fieldWithFocus: NSResponder? { (window.firstResponder as? NSTextView)?.delegate as? NSResponder }

    private func snapshot(_ name: String) throws {
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            window.contentView!.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let view = window.contentView!.superview!
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("snapshots")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try image.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("\(name)-\(suffix).png"))
        }
        window.appearance = nil
    }

    func testEmptyWindow() async throws {
        try await show(ContentView(queue: JobQueue(settings: { ExtractionSettings() }), selection: .constant(nil)))
        assertShows("Drop files here")
        assertShows("Open…", role: "AXButton")
        try snapshot("empty")
    }

    func testDroppedFilesAreQueued() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        let view = ContentView(queue: queue, selection: .constant(nil))
        XCTAssertFalse(view.drop([NSItemProvider(object: "just text" as NSString)]))
        let archives = [try makeZip("one.zip"), try makeZip("two.zip")]
        XCTAssertTrue(view.drop(archives.map { NSItemProvider(object: $0 as NSURL) }))
        try await wait { queue.jobs.count == 2 && !queue.hasUnfinished }
        XCTAssertTrue(queue.jobs.allSatisfy { $0.resultItem != nil })
    }

    func testResultsAndErrors() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        let bad = folder.appendingPathComponent("holiday photos.zip")
        try Data("PK\u{3}\u{4}nonsense".utf8).write(to: bad)
        queue.add([try makeZip("recipes.zip"), bad])
        try await finish(queue)
        try await show(ContentView(queue: queue, selection: .constant(nil)))
        assertShows("recipes.zip")
        assertShows("1 file, 5 bytes in “recipes”")
        assertShows("Show in Finder", role: "AXButton")
        assertShows("The archive is damaged")
        try snapshot("results")
        try await press("Remove holiday photos.zip from list")
        XCTAssertEqual(queue.jobs.map(\.name), ["recipes.zip"])
        try await press("Clear finished")
        assertShows("Drop files here")
    }

    func testPasswordPrompt() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        try await show(ContentView(queue: queue, selection: .constant(nil)))
        queue.add([try lockedArchive()])
        try await wait { queue.jobs[0].needsAnswer }
        try await settle()
        assertShows("This archive needs a password.")
        try await wait { self.fieldWithFocus is NSSecureTextField }
        queue.jobs[0].submit(password: "wrong")
        try await wait { queue.jobs[0].status == .needsPassword(previousWasWrong: true) }
        try await settle()
        assertShows("That password didn’t work. Try again.")
        try snapshot("password")
        // Typed through the real field this time.
        try await typePassword("walnut")
        try await press("Extract")
        try await finish(queue)
        XCTAssertNotNil(queue.jobs[0].resultItem)
    }

    func testLargeOutputPrompt() async throws {
        var settings = ExtractionSettings()
        settings.limits.askAboveItems = 0
        let queue = JobQueue(settings: { settings })
        queue.add([try makeZip("stop.zip"), try makeZip("go.zip")])
        try await wait { queue.jobs.allSatisfy(\.needsAnswer) }
        try await show(ContentView(queue: queue, selection: .constant(nil)))
        assertShows("unusually large")
        try snapshot("large")
        try await press("Stop")
        try await press("Continue")
        try await finish(queue)
        XCTAssertEqual(queue.jobs[0].status, .cancelled)
        XCTAssertNotNil(queue.jobs[1].resultItem)
    }

    func testSettings() async throws {
        try await show(GeneralSettings().fixedSize(), width: SettingsView.width, height: 400)
        for text in ["Theme", "Show the result in Finder", "Play a sound", "Keep Walnut open when finished", "Forget All"] { assertShows(text) }
        assertNothingIsCutOff()
        try snapshot("settings-general")
        window.close()
        try await show(ExtractingSettings().fixedSize(), width: SettingsView.width, height: 400)
        for text in ["Same folder as the archive", "Skip the extra folder", "Move the archive to the Trash"] { assertShows(text) }
        assertNothingIsCutOff()
        try snapshot("settings-extracting")
        window.close()
        try await show(CreatingSettings().fixedSize(), width: SettingsView.width, height: 400)
        for text in ["Format", "Compression", "A good balance."] { assertShows(text) }
        assertNothingIsCutOff()
        try snapshot("settings-creating")
    }

    func testTheme() async throws {
        let before = UserDefaults.standard.object(forKey: Preferences.theme)
        defer {
            UserDefaults.standard.set(before, forKey: Preferences.theme)
            Theme.saved.apply()
        }
        func isDark(_ window: NSWindow) -> Bool { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
        try await show(GeneralSettings().frame(width: 440).fixedSize(), width: 440, height: 380)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        // Chosen in the real control, and applied to other windows straight away.
        for (title, dark) in [("Dark", true), ("Light", false)] {
            try await press(title, role: "AXRadioButton")
            XCTAssertEqual(Theme.saved.rawValue, title.lowercased())
            XCTAssertEqual(isDark(window), dark, title)
            XCTAssertEqual(isDark(other), dark, title)
        }
        try await press("System", role: "AXRadioButton")
        XCTAssertNil(NSApp.appearance, "should follow macOS again")
        UserDefaults.standard.set("nonsense", forKey: Preferences.theme)
        XCTAssertEqual(Theme.saved, .system)
    }

    func testAboutAndHelp() async throws {
        try await show(AboutView(), width: 380, height: 560)
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let version = "Version \(info["CFBundleShortVersionString"]!) (\(info["CFBundleVersion"]!))"
        for text in [version, "libarchive 3.8.12, 7-Zip 26.07 and liblzma 5.8.5", "may not be used to develop a RAR"] { assertShows(text) }
        assertShows("Licenses…", role: "AXButton")
        try snapshot("about")
        window.close()
        try await show(LicensesView(), width: 560, height: 440)
        try snapshot("licenses")
        for license in LicensesView.all {
            XCTAssertGreaterThan(LicensesView.text(of: license.id)?.count ?? 0, 500, "\(license.title) is missing")
        }
        window.close()
        try await show(HelpView(), width: 460, height: 440)
        for topic in HelpView.topics { assertShows(topic.1) }
        try snapshot("help")
    }

    func testTrashIsOffByDefaultAndWorksWhenOn() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "walnut-test"))
        defaults.removePersistentDomain(forName: "walnut-test")
        XCTAssertFalse(ExtractionSettings(defaults: defaults).trashWhenDone)
        let fresh = ExtractionSettings(defaults: defaults)
        XCTAssertFalse(fresh.revealWhenDone || fresh.skipsSingleFolder || fresh.playsSound || fresh.staysOpen)
        XCTAssertEqual(fresh.compression, .normal)
        XCTAssertNil(ExtractionSettings(defaults: defaults).fixedFolder)

        var settings = ExtractionSettings()
        settings.trashWhenDone = true
        let bad = folder.appendingPathComponent("bad.zip")
        try Data("PK\u{3}\u{4}nonsense".utf8).write(to: bad)
        let good = try makeZip("walnut-test-\(UUID().uuidString).zip")
        let queue = JobQueue(settings: { settings })
        queue.add([good, bad])
        try await finish(queue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: good.path), queue.jobs[0].note ?? "")
        XCTAssertNil(queue.jobs[0].note)
        // Don't leave test files in the user's Trash.
        try FileManager.default.removeItem(at: XCTUnwrap(queue.jobs[0].trashedArchive))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bad.path), "failed archives must stay")
    }
}

/// Creating archives, from the window down to the file.
extension InterfaceTests {
    private func makeFolder() throws -> URL {
        let items = folder.appendingPathComponent("Holiday")
        try FileManager.default.createDirectory(at: items, withIntermediateDirectories: true)
        try Data("sun".utf8).write(to: items.appendingPathComponent("beach.txt"))
        return items
    }

    func testDroppingAFolderOffersToCompressIt() async throws {
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.open([try makeFolder(), try makeZip("one.zip")])
        XCTAssertEqual(queue.draft?.items.count, 2, "a mix is compressed together")
        XCTAssertEqual(queue.draft?.name, "Archive")
        XCTAssertTrue(queue.jobs.isEmpty)
        queue.draft = nil
        queue.open([folder.appendingPathComponent("one.zip")])
        XCTAssertNil(queue.draft)
        try await finish(queue)
        XCTAssertNotNil(queue.jobs[0].resultItem)
    }

    func testFinderService() throws {
        let services = try XCTUnwrap(Bundle.main.infoDictionary?["NSServices"] as? [[String: Any]])
        let message = try XCTUnwrap(services.first?["NSMessage"] as? String)
        let delegate = AppDelegate()
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString(message + ":userData:error:")), "Info.plist and the code disagree")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let items = [try makeFolder(), try makeZip("one.zip")]
        pasteboard.writeObjects(items as [NSURL])
        var error: NSString = ""
        delegate.compressItems(pasteboard, userData: "", error: &error)
        defer { JobQueue.shared.draft = nil }
        XCTAssertEqual(error, "")
        XCTAssertEqual(JobQueue.shared.draft?.items.map(\.lastPathComponent), ["Holiday", "one.zip"])
    }

    func testNewArchiveWindow() async throws {
        // These tests share the real app's settings, so put them back.
        let before = UserDefaults.standard.object(forKey: Preferences.newArchiveFormat)
        UserDefaults.standard.set("sevenZip", forKey: Preferences.newArchiveFormat)
        defer { UserDefaults.standard.set(before, forKey: Preferences.newArchiveFormat) }
        let queue = JobQueue(settings: { ExtractionSettings() })
        try await show(NewArchiveView(draft: NewArchiveDraft(items: [try makeFolder()])) { queue.create($0) }, width: 420, height: 400)
        assertShows("Compress “Holiday”")
        try snapshot("new-7z")
        try await press("Protect with a password", role: "AXCheckBox")
        assertShows("Also hide the file names")
        // Typed into the real fields, moving between them with Tab.
        try await typePassword("walnut")
        let first = fieldWithFocus
        (window.firstResponder as? NSTextView)?.insertTab(nil)   // the Tab key
        try await typePassword("walnuts", notIn: first)
        assertShows("The passwords don’t match.")
        XCTAssertFalse(isEnabled("Create"))
        try snapshot("new-password")
        try XCTUnwrap(window.firstResponder as? NSTextView).deleteBackward(nil)
        try await settle()
        XCTAssertTrue(isEnabled("Create"))
        try await press("Create")
        try await finish(queue)

        let made = try XCTUnwrap(queue.jobs.first?.resultItem, "\(String(describing: queue.jobs.first?.status))")
        XCTAssertEqual(made.lastPathComponent, "Holiday.7z")
        XCTAssertNil(try Data(contentsOf: made).range(of: "beach".data(using: .utf16LittleEndian)!), "names should be hidden")

        // Now open it again, in the same queue.
        queue.open([made])
        let job = queue.jobs[1]
        try await wait { job.status == .needsPassword(previousWasWrong: false) }
        job.submit(password: "walnut")
        try await finish(queue)
        let text = try String(contentsOf: XCTUnwrap(job.resultItem).appendingPathComponent("Holiday/beach.txt"), encoding: .utf8)
        XCTAssertEqual(text, "sun")

        window.close()
        try await show(ContentView(queue: queue, selection: .constant(nil)))
        assertShows("packed into")
        try snapshot("created")
    }

    func testEveryFormatInTheSandbox() async throws {
        let items = try makeFolder()
        let queue = JobQueue(settings: { ExtractionSettings() })
        for format in ArchiveOptions.Format.allCases {
            queue.create(NewArchive(items: [items], name: "Made", folder: folder, options: ArchiveOptions(format: format)))
        }
        try await finish(queue)
        XCTAssertEqual(queue.jobs.compactMap { $0.resultItem?.lastPathComponent }, ["Made.zip", "Made.7z", "Made.tar.gz"])
    }

    func testCancellingCreationLeavesNothing() async throws {
        let big = folder.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: big.path, contents: Data((0..<30_000_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 11) }))
        let queue = JobQueue(settings: { ExtractionSettings() })
        queue.create(NewArchive(items: [big], name: "Big", folder: folder, options: ArchiveOptions(format: .sevenZip)))
        try await wait { queue.jobs[0].status == .working }
        queue.jobs[0].cancel()
        try await finish(queue)
        XCTAssertEqual(queue.jobs[0].status, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["big.bin"])
    }
}
