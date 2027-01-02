import XCTest
@testable import Walnut

/// Uses the running app's own menu bar.
@MainActor
final class MenuTests: XCTestCase {
    private func item(_ path: String...) throws -> (NSMenu, Int) {
        var menu = try XCTUnwrap(NSApp.mainMenu)
        for (depth, title) in path.enumerated() {
            menu.update()
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title }, "no “\(title)” in \(menu.items.map(\.title))")
            if depth == path.count - 1 { return (menu, index) }
            menu = try XCTUnwrap(menu.items[index].submenu)
        }
        throw XCTSkip()
    }

    private func choose(_ path: String...) async throws {
        let (menu, index) = try path.count == 2 ? item(path[0], path[1]) : item(path[0])
        XCTAssertTrue(menu.items[index].isEnabled, "\(path) is disabled")
        menu.performActionForItem(at: index)
        try await Task.sleep(nanoseconds: 700_000_000)
    }

    private func visibleWindow(_ title: String) -> NSWindow? { NSApp.windows.first { $0.title == title && $0.isVisible } }

    func testAboutHelpAndSettingsOpen() async throws {
        let app = try XCTUnwrap(NSApp.mainMenu?.items.first?.title.isEmpty == false ? NSApp.mainMenu?.items.first?.title : "Walnut")
        try await choose(app, "About Walnut")
        let about = try XCTUnwrap(visibleWindow("About Walnut"), "\(NSApp.windows.map(\.title))")
        XCTAssertFalse(about.styleMask.contains(.resizable) && about.contentMaxSize.width > 2000, "should not stretch")
        about.close()

        try await choose("Help", "Walnut Help")
        try XCTUnwrap(visibleWindow("Walnut Help")).close()

        let before = Set(NSApp.windows.filter(\.isVisible))
        try await choose(app, "Settings…")
        let settings = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !before.contains($0) }, "no settings window")
        XCTAssertEqual(settings.contentView?.frame.width ?? 0, SettingsView.width, accuracy: 20)
        XCTAssertLessThan(settings.frame.height, 500)
        settings.close()
    }

    func testFileMenu() async throws {
        for title in ["Open…", "Browse Archive…", "New Archive…"] {
            let (menu, index) = try item("File", title)
            XCTAssertTrue(menu.items[index].isEnabled, title)
            try await choose("File", title)
            let panel = try XCTUnwrap(NSApp.windows.first { $0 is NSOpenPanel && $0.isVisible } as? NSOpenPanel, "\(title) opened no panel")
            XCTAssertEqual(panel.canChooseDirectories, title == "New Archive…")
            XCTAssertEqual(panel.allowedContentTypes.isEmpty, title == "New Archive…", "anything can be compressed, but only archives opened")
            panel.cancel(nil)
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        for title in ["Show in Finder", "Cancel", "Clear Finished"] {
            let (menu, index) = try item("File", title)
            XCTAssertFalse(menu.items[index].isEnabled, "\(title) has nothing to act on")
        }
    }

    /// Goes by what macOS says about real files, as the panel does.
    func testOnlyArchivesCanBeOpened() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func canOpen(_ name: String) throws -> Bool {
            let file = folder.appendingPathComponent(name)
            try Data("x".utf8).write(to: file)
            let type = try XCTUnwrap(file.resourceValues(forKeys: [.contentTypeKey]).contentType)
            return OpenPanel.archiveTypes.contains { type.conforms(to: $0) }
        }
        for name in ["a.zip", "a.7z", "a.rar", "a.iso", "a.tar", "a.tgz", "a.tar.gz", "A.ZIP", "b.RAR"] { XCTAssertTrue(try canOpen(name), name) }
        for name in ["a.jpg", "a.pdf", "a.txt", "a.docx", "a.mp4", "a.dmg", "a.pkg", "a"] { XCTAssertFalse(try canOpen(name), name) }
    }

    func testNoShortcutIsUsedTwice() throws {
        var seen: [String: String] = [:]
        func walk(_ menu: NSMenu) {
            menu.update()
            for item in menu.items {
                if !item.keyEquivalent.isEmpty, !item.isHidden, !item.isAlternate {
                    let key = "\(item.keyEquivalentModifierMask.rawValue)-\(item.keyEquivalent)"
                    if let other = seen[key], other != item.title { XCTFail("“\(item.title)” and “\(other)” share a shortcut") }
                    seen[key] = item.title
                }
                if let submenu = item.submenu { walk(submenu) }
            }
        }
        walk(try XCTUnwrap(NSApp.mainMenu))
        XCTAssertGreaterThan(seen.count, 8)
    }
}
