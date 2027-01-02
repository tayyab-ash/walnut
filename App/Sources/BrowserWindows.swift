import SwiftUI
import WalnutCore

/// The windows that show what's inside an archive, one for each archive.
@MainActor
final class BrowserWindows {
    static let shared = BrowserWindows()
    private(set) var controllers: [BrowserWindowController] = []

    func open(_ urls: [URL]) {
        NSApp.activate(ignoringOtherApps: true)
        for url in urls where url.isFileURL {
            if let existing = controllers.first(where: { $0.browser.archive.standardizedFileURL == url.standardizedFileURL }) {
                existing.window?.makeKeyAndOrderFront(nil)
                continue
            }
            let controller = BrowserWindowController(archive: url)
            controller.onClose = { [weak self, unowned controller] in self?.controllers.removeAll { $0 === controller } }
            controllers.append(controller)
            controller.showWindow(nil)
        }
    }

    var isSaving: Bool { controllers.contains { $0.browser.isSaving } }
    func cancelAll() { controllers.forEach { $0.browser.cancel() } }
    func closeAll() { controllers.forEach { $0.browser.close() } }

    /// Previews from a time when Walnut didn't get to quit properly.
    func removeLeftovers() {
        DispatchQueue.global(qos: .utility).async {
            HoldingFolder.removeAbandoned(in: ArchiveBrowser.previewsFolder)
            HoldingFolder.removeAbandoned(in: FileManager.default.temporaryDirectory)
        }
    }
}

@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate {
    let browser: ArchiveBrowser
    var onClose: () -> Void = {}
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .init("search"))
    private let isScoped: Bool
    private static var cascade = NSPoint.zero

    init(archive: URL) {
        browser = ArchiveBrowser(archive: archive)
        isScoped = archive.startAccessingSecurityScopedResource()
        let window = BrowserWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 440),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.identifier = .init("browser")
        window.title = archive.lastPathComponent
        window.representedURL = archive
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 480, height: 260)
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: BrowserView(browser: browser))
        window.setContentSize(NSSize(width: 620, height: 440))

        let toolbar = NSToolbar(identifier: "browser")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        searchItem.searchField.delegate = self
        searchItem.searchField.placeholderString = "Search"
        searchItem.resignsFirstResponderWithCancel = true
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.find = { [weak self] in self?.searchItem.beginSearchInteraction() }

        window.center()
        Self.cascade = window.cascadeTopLeft(from: Self.cascade)
        Task { await browser.load() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func controlTextDidChange(_ notification: Notification) { browser.search(searchItem.searchField.stringValue) }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, searchItem.itemIdentifier] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        id == searchItem.itemIdentifier ? searchItem : nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard browser.isSaving else { return true }
        let alert = NSAlert()
        alert.messageText = "Stop and close?"
        alert.informativeText = "Walnut is still taking files out of “\(browser.name)”. Anything unfinished will be removed."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Stop and Close")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        browser.close()
        if isScoped { browser.archive.stopAccessingSecurityScopedResource() }
        onClose()
        // AppKit can hold on to a closed window for a long time. Let go of
        // what's in it, because a large archive's list takes real memory.
        DispatchQueue.main.async { [window] in
            window?.toolbar = nil
            window?.contentViewController = nil
            window?.delegate = nil
        }
    }
}

final class BrowserWindow: NSWindow {
    var find: () -> Void = {}

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "f" {
            find()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
