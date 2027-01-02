import Quartz
import XCTest
@testable import Walnut
import WalnutCore

/// Looking inside archives, in the real app with its sandbox.
@MainActor
final class BrowserTests: AppTestCase {
    private var controllers: [BrowserWindowController] { BrowserWindows.shared.controllers }

    override func tearDown() async throws {
        controllers.forEach { $0.close() }
        XCTAssertTrue(controllers.isEmpty)
        UserDefaults.standard.removeObject(forKey: Preferences.browsesOnOpen)
        try await super.tearDown()
    }

    /// Trip/{map.txt, Photos/{a.txt, b.txt}}, notes.txt
    private func makeTrip(format: ArchiveOptions.Format = .zip) async throws -> URL {
        let source = folder.appendingPathComponent("source")
        let photos = source.appendingPathComponent("Trip/Photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        for (path, text) in [("Trip/map.txt", "map"), ("Trip/Photos/a.txt", "first photo"), ("Trip/Photos/b.txt", "second"), ("notes.txt", "notes!")] {
            try text.write(to: source.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let items = [source.appendingPathComponent("Trip"), source.appendingPathComponent("notes.txt")], place = folder!
        return try await Task.detached {
            try CreationTask(items: items, destination: place, name: "Holiday", options: ArchiveOptions(format: format), limits: ExtractionLimits()) { _ in }.run().archive
        }.value
    }

    private func browse(_ archive: URL) async throws -> (BrowserWindowController, ArchiveBrowser) {
        BrowserWindows.shared.open([archive])
        let controller = try XCTUnwrap(controllers.last)
        try await wait { controller.browser.catalog != nil || controller.browser.question != nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        return (controller, controller.browser)
    }

    private func outline(in controller: BrowserWindowController) throws -> ContentsOutline {
        func find(_ view: NSView) -> ContentsOutline? { view as? ContentsOutline ?? view.subviews.lazy.compactMap(find).first }
        return try XCTUnwrap(find(controller.window!.contentView!), "no list")
    }

    private func names(_ outline: NSOutlineView) -> [String] {
        (0..<outline.numberOfRows).map { (outline.item(atRow: $0) as! ArchiveNode).name }
    }

    private func node(_ name: String, _ browser: ArchiveBrowser) throws -> ArchiveNode {
        try XCTUnwrap(browser.catalog?.root.descendants.first { $0.name == name })
    }

    private func snapshot(_ name: String, _ window: NSWindow) throws {
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            let view = window.contentView!.superview!
            let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let place = FileManager.default.temporaryDirectory.appendingPathComponent("snapshots")
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try image.representation(using: .png, properties: [:])!.write(to: place.appendingPathComponent("\(name)-\(suffix).png"))
        }
        window.appearance = nil
    }

    func testListsSortsAndSearches() async throws {
        let (controller, browser) = try await browse(makeTrip())
        let list = try outline(in: controller)
        XCTAssertEqual(names(list), ["Trip", "notes.txt"], "folders come first")
        list.expandItem(nil, expandChildren: true)
        XCTAssertEqual(names(list), ["Trip", "Photos", "a.txt", "b.txt", "map.txt", "notes.txt"])
        list.selectRowIndexes([1, 5], byExtendingSelection: false)
        try await wait { browser.selected.map(\.name) == ["Photos", "notes.txt"] }
        try snapshot("browser", controller.window!)

        list.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        XCTAssertEqual(names(list), ["Trip", "Photos", "a.txt", "b.txt", "map.txt", "notes.txt"])
        XCTAssertEqual(list.selectedRowIndexes, [1, 5], "the selection should survive sorting")
        list.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        XCTAssertEqual(names(list), ["Trip", "Photos", "b.txt", "a.txt", "map.txt", "notes.txt"])

        browser.search("TXT")
        try await wait { browser.matches?.count == 4 && list.numberOfRows == 4 }
        XCTAssertEqual(names(list), ["notes.txt", "map.txt", "b.txt", "a.txt"])
        // Photos was selected too, but isn't shown any more.
        try await wait { browser.selected.map(\.name) == ["notes.txt"] }
        try snapshot("browser-search", controller.window!)
        browser.search("")
        try await wait { browser.matches == nil && list.numberOfRows == 6 }
        browser.search("nothing like this")
        try await wait { browser.matches?.isEmpty == true && browser.selected.isEmpty }
        browser.search("")
        try await wait { browser.matches == nil && list.numberOfRows == 6 }
    }

    func testOneWindowPerArchiveAndNothingLeftAfterwards() async throws {
        let archive = try await makeTrip()
        let file = try await useAndClose(archive)
        try await wait { self.controllers.isEmpty }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the preview was left behind")
        let closed = Date()
        while catalog != nil, Date().timeIntervalSince(closed) < 6 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNil(catalog, "the list of files is still in memory")
    }

    private weak var catalog: ArchiveCatalog?

    /// On its own, so that nothing in the test holds on to the window.
    private func useAndClose(_ archive: URL) async throws -> URL {
        let (controller, opened) = try await browse(archive)
        catalog = opened.catalog
        BrowserWindows.shared.open([archive])
        XCTAssertEqual(controllers.count, 1)
        let found = await opened.preview(try node("a.txt", opened))
        let file = try XCTUnwrap(found)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first photo")
        let again = await opened.preview(try node("a.txt", opened))
        XCTAssertEqual(again, file, "the same preview is made only once")
        XCTAssertFalse(opened.isSaving)
        controller.window?.performClose(nil)
        return file
    }

    /// Goes through the same objects that Finder talks to.
    func testDroppedItems() async throws {
        for format in ArchiveOptions.Format.allCases {
            let (controller, browser) = try await browse(makeTrip(format: format))
            let list = try outline(in: controller)
            list.expandItem(nil, expandChildren: true)
            // a.txt is inside Trip, so it must not come a second time.
            list.selectRowIndexes([0, 2, 5], byExtendingSelection: false)
            try await wait { browser.selected.count == 3 }
            let source = try XCTUnwrap(list.dataSource)
            let items = [0, 2, 5].map { list.item(atRow: $0)! }
            let providers = items.map { source.outlineView?(list, pasteboardWriterForItem: $0) as? NSFilePromiseProvider }
            XCTAssertNotNil(providers[0])
            XCTAssertNil(providers[1])
            XCTAssertEqual(providers[0]?.fileType, "public.folder")
            source.outlineView?(list, draggingSession: NSDraggingSession(), willBeginAt: .zero, forItems: items)

            let desk = folder.appendingPathComponent("desk")
            try FileManager.default.createDirectory(at: desk, withIntermediateDirectories: true)
            try "mine".write(to: desk.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
            for provider in providers.compactMap({ $0 }) {
                let delegate = try XCTUnwrap(provider.delegate)
                let name = delegate.filePromiseProvider(provider, fileNameForType: provider.fileType)
                let done = expectation(description: name)
                delegate.filePromiseProvider(provider, writePromiseTo: desk.appendingPathComponent(name)) { error in
                    XCTAssertNil(error)
                    done.fulfill()
                }
                await fulfillment(of: [done], timeout: 10)
            }
            let found = try FileManager.default.subpathsOfDirectory(atPath: desk.path).sorted()
            XCTAssertEqual(found, ["Trip", "Trip/Photos", "Trip/Photos/a.txt", "Trip/Photos/b.txt", "Trip/map.txt", "notes 2.txt", "notes.txt"], "\(format)")
            XCTAssertEqual(try String(contentsOf: desk.appendingPathComponent("notes.txt"), encoding: .utf8), "mine")
            XCTAssertEqual(browser.outcome?.text, "Saved 2 items in “desk”.")
            XCTAssertFalse(browser.isSaving)
            controller.close()
            for item in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) { try FileManager.default.removeItem(at: item) }
        }
    }

    /// A list only selects in the active window, and tests run in the background.
    private func pretendToBeActive(_ body: () async throws -> Void) async throws {
        let selector = #selector(getter: NSWindow.isKeyWindow)
        let original = try XCTUnwrap(class_getInstanceMethod(NSWindow.self, selector))
        let answer: @convention(block) (AnyObject) -> Bool = { _ in true }
        class_replaceMethod(BrowserWindow.self, selector, imp_implementationWithBlock(answer), method_getTypeEncoding(original))
        defer { class_replaceMethod(BrowserWindow.self, selector, method_getImplementation(original), method_getTypeEncoding(original)) }
        try await body()
    }

    /// Real events.
    func testMouseAndKeyboard() async throws {
        try await pretendToBeActive { try await useMouseAndKeyboard() }
    }

    private func useMouseAndKeyboard() async throws {
        let (controller, browser) = try await browse(makeTrip())
        let list = try outline(in: controller), window = try XCTUnwrap(controller.window)
        func click(row: Int, count: Int = 1, modifiers: NSEvent.ModifierFlags = []) {
            let place = list.convert(NSPoint(x: 60, y: list.rect(ofRow: row).midY), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: place, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
            }
            NSApp.postEvent(event(.leftMouseUp), atStart: false)   // the list waits for this
            window.sendEvent(event(.leftMouseDown))
        }
        func key(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) {
            list.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
        }
        // Whatever is under the pointer has to let a drag begin.
        let middle = list.convert(NSPoint(x: 60, y: list.rect(ofRow: 1).midY), to: nil)
        let touched = try XCTUnwrap(window.contentView?.superview?.hitTest(middle))
        XCTAssertTrue(touched.isDescendant(of: list) && touched.acceptsFirstMouse(for: nil))
        XCTAssertTrue(window.firstResponder === list, "the keyboard should work straight away")
        click(row: 1)
        try await wait { browser.selected.map(\.name) == ["notes.txt"] }
        click(row: 0, modifiers: .command)
        try await wait { browser.selected.map(\.name) == ["Trip", "notes.txt"] }

        click(row: 0)
        click(row: 0, count: 2)
        try await wait { list.numberOfRows == 4 }
        XCTAssertEqual(names(list), ["Trip", "Photos", "map.txt", "notes.txt"])

        click(row: 3)
        try await wait { browser.selected.map(\.name) == ["notes.txt"] }
        key(" ", code: 49)
        try await wait { QLPreviewPanel.shared().isVisible }
        defer { QLPreviewPanel.shared().orderOut(nil) }
        // Quick Look only asks the active app what to show.
        guard NSApp.isActive else { return print("Quick Look’s contents weren’t checked: Walnut isn’t the active app") }
        try await wait { list.isShowingPreview }
        XCTAssertEqual((QLPreviewPanel.shared().currentPreviewItem as? NSURL)?.lastPathComponent, "notes.txt")
        key(" ", code: 49)
        try await wait { !list.isShowingPreview }
    }

    func testSaveSelected() async throws {
        let (controller, browser) = try await browse(makeTrip())
        let desk = folder.appendingPathComponent("desk")
        try FileManager.default.createDirectory(at: desk, withIntermediateDirectories: true)
        await browser.save([try node("Photos", browser)], to: desk)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: desk.path).sorted(), ["Photos", "Photos/a.txt", "Photos/b.txt"])
        XCTAssertEqual(browser.outcome?.text, "Saved “Photos” in “desk”.")
        XCTAssertEqual(browser.outcome?.items.map(\.path), [desk.appendingPathComponent("Photos").path])
        try await Task.sleep(nanoseconds: 200_000_000)
        try snapshot("browser-saved", controller.window!)

        try Data("changed".utf8).write(to: browser.archive)
        await browser.save([try node("notes.txt", browser)], to: desk)
        XCTAssertEqual(browser.outcome?.failed, true)
        XCTAssertEqual(browser.outcome?.text.hasPrefix("The archive has changed"), true)
    }

    func testPasswordIsAskedOncePerWindow() async throws {
        let (controller, browser) = try await browse(lockedArchive())
        let file = try XCTUnwrap(browser.catalog?.root.descendants.first { $0.kind == .file })
        XCTAssertTrue(file.isEncrypted)
        let desk = folder.appendingPathComponent("desk")
        try FileManager.default.createDirectory(at: desk, withIntermediateDirectories: true)

        let first = Task { await browser.save([file], to: desk) }
        try await wait { browser.question == .password(previousWasWrong: false) }
        try await wait { controller.window?.attachedSheet != nil }
        browser.answer(.password("wrong"))
        try await wait { browser.question == .password(previousWasWrong: true) }
        try await Task.sleep(nanoseconds: 300_000_000)
        try snapshot("browser-password", XCTUnwrap(controller.window?.attachedSheet))
        browser.answer(.password("walnut"))
        await first.value
        XCTAssertEqual(browser.outcome?.failed, false)
        await browser.save([file], to: desk)   // would hang here if it asked again
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: desk.path).count, 2)
        try await wait { controller.window?.attachedSheet == nil }
        controller.close()

        // A new window knows nothing about it, and Cancel leaves nothing.
        let (_, other) = try await browse(browser.archive)
        let second = Task { await other.save([try! self.node(file.name, other)], to: desk) }
        try await wait { other.question != nil }
        other.cancel()
        await second.value
        XCTAssertNil(other.outcome)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: desk.path).count, 2)
    }

    func testDamagedArchive() async throws {
        let bad = folder.appendingPathComponent("bad.zip")
        try Data("PK\u{3}\u{4}nonsense".utf8).write(to: bad)
        BrowserWindows.shared.open([bad])
        let controller = try XCTUnwrap(controllers.last)
        try await wait { if case .failed(.damaged) = controller.browser.state { return true } else { return false } }
        try await Task.sleep(nanoseconds: 200_000_000)
        try snapshot("browser-damaged", controller.window!)
    }

    func testFinderServiceAndDoubleClickSetting() async throws {
        let services = try XCTUnwrap(Bundle.main.infoDictionary?["NSServices"] as? [[String: Any]])
        XCTAssertEqual(services.compactMap { $0["NSMessage"] as? String }, ["compressItems", "browseItems"])
        XCTAssertTrue(AppDelegate.instancesRespond(to: NSSelectorFromString("browseItems:userData:error:")))
        let archive = try await makeTrip()
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.writeObjects([archive as NSURL])
        let delegate = try XCTUnwrap(AppDelegate.shared)
        var error: NSString = ""
        delegate.browseItems(pasteboard, userData: "", error: &error)
        XCTAssertEqual(error, "")
        XCTAssertEqual(controllers.map(\.browser.archive.lastPathComponent), ["Holiday.zip"])
        XCTAssertTrue(JobQueue.shared.hasOtherWindows(), "Walnut must not quit by itself now")
        controllers.forEach { $0.close() }

        UserDefaults.standard.set(true, forKey: Preferences.browsesOnOpen)
        let before = JobQueue.shared.jobs.count
        delegate.application(NSApp, open: [archive])
        XCTAssertEqual(controllers.count, 1)
        XCTAssertEqual(JobQueue.shared.jobs.count, before)
    }
}
