import SwiftUI
import UniformTypeIdentifiers
import WalnutCore

@main
struct WalnutApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var queue = JobQueue.shared
    @State private var selection: ArchiveJob.ID?

    var body: some Scene {
        Window("Walnut", id: "main") {
            ContentView(queue: queue, selection: $selection)
        }
        .defaultSize(width: 460, height: 380)
        .windowResizability(.contentMinSize)
        .commands {
            WindowCommands()
            CommandGroup(replacing: .newItem) {
                Button("Open…") { OpenPanel.chooseArchives(for: queue) }
                    .keyboardShortcut("o")
                Button("Browse Archive…") { OpenPanel.browseArchives() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("New Archive…") { OpenPanel.chooseFiles(for: queue) }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button("Show in Finder") { selected?.showInFinder() }
                    .keyboardShortcut("r")
                    .disabled(selected?.resultItem == nil)
                Button("Cancel") { selected?.cancel() }
                    .keyboardShortcut(".")
                    .disabled(selected?.isDone ?? true)
                Button("Clear Finished") { queue.clearFinished() }
                    .keyboardShortcut("k")
                    .disabled(!queue.hasFinished)
            }
        }

        Window("About Walnut", id: "about") { AboutView() }
            .windowResizability(.contentSize)
            .commandsRemoved()   // or it would also be listed in the Window menu

        Window("Walnut Help", id: "help") { HelpView() }
            .windowResizability(.contentSize)
            .commandsRemoved()

        Settings { SettingsView() }
    }

    /// The selected archive, or the only one.
    private var selected: ArchiveJob? {
        queue.jobs.first { $0.id == selection } ?? (queue.jobs.count == 1 ? queue.jobs.first : nil)
    }
}

/// The commands that open windows. Also passes SwiftUI's way of doing that on
/// to the app delegate, because commands exist even when the app was started
/// without any window.
private struct WindowCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        let _ = AppDelegate.openMainWindow = { openWindow(id: "main") }
        CommandGroup(replacing: .appInfo) {
            Button("About Walnut") { openWindow(id: "about") }
        }
        CommandGroup(replacing: .help) {
            Button("Walnut Help") { openWindow(id: "help") }
                .keyboardShortcut("?")
        }
    }
}

@MainActor
enum OpenPanel {
    /// Everything else is greyed out when choosing an archive.
    static let archiveTypes = ArchiveFormat.fileExtensions.compactMap { UTType(filenameExtension: $0) }

    static func chooseArchives(for queue: JobQueue) {
        queue.userTookOver()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = archiveTypes
        panel.message = "Choose archives to extract"
        panel.prompt = "Extract"
        panel.begin { response in
            if response == .OK { queue.add(panel.urls) }
        }
    }
}

extension OpenPanel {
    static func browseArchives() {
        JobQueue.shared.userTookOver()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = archiveTypes
        panel.message = "Choose an archive to look inside, without extracting it"
        panel.prompt = "Browse"
        panel.begin { response in
            if response == .OK { BrowserWindows.shared.open(panel.urls) }
        }
    }

    static func chooseFiles(for queue: JobQueue) {
        queue.userTookOver()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "Choose files and folders to put in a new archive"
        panel.prompt = "Choose"
        panel.begin { response in
            if response == .OK { queue.compress(panel.urls) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var openMainWindow: (() -> Void)?
    /// NSApp.delegate is SwiftUI's own, which only passes calls on.
    @MainActor static private(set) weak var shared: AppDelegate?
    // NSApplication.launchIsDefaultUserInfoKey should say whether the user opened
    // the app, but about one time in seven it's wrong. So go by what happens.
    private var hasLaunched = false

    @MainActor private var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true && ($0.isVisible || $0.isMiniaturized) }
    }

    /// macOS opens no window when it starts Walnut only to run a service.
    @MainActor func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow {
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            Self.openMainWindow?()
        }
    }

    /// Before any window appears, so that it doesn't flash in the wrong theme.
    @MainActor func applicationWillFinishLaunching(_ notification: Notification) {
        Self.shared = self
        Theme.saved.apply()
    }

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        hasLaunched = true
        BrowserWindows.shared.removeLeftovers()
    }

    /// The Dock icon was clicked while Walnut was open.
    @MainActor func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        JobQueue.shared.userTookOver()
        return true
    }

    /// "Compress with Walnut…" in Finder's right-click menu. Info.plist refers
    /// to this method by name.
    @MainActor @objc func compressItems(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "Walnut couldn’t read the selected items."
            return
        }
        // macOS opens no window when it starts Walnut only for this.
        if mainWindow == nil { JobQueue.shared.wasStartedFromFinder = true }
        // Always compress here, even archives: that's what the menu says.
        JobQueue.shared.compress(urls)
        showMainWindow()
    }

    /// "Browse with Walnut" in the same menu.
    @MainActor @objc func browseItems(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            error.pointee = "Walnut couldn’t read the selected archive."
            return
        }
        BrowserWindows.shared.open(urls)
    }

    /// Files double-clicked in Finder, chosen with Open With, or dropped on the Dock icon.
    @MainActor func application(_ application: NSApplication, open urls: [URL]) {
        if UserDefaults.standard.bool(forKey: Preferences.browsesOnOpen), !urls.isEmpty, urls.allSatisfy(ArchiveFormat.looksLikeArchive) {
            let startedForThis = !hasLaunched
            BrowserWindows.shared.open(urls)
            // macOS also opens the main window then, and it has nothing to show.
            if startedForThis { DispatchQueue.main.async { self.mainWindow?.close() } }
            return
        }
        // They come this early only if they are the reason Walnut was started.
        if !hasLaunched { JobQueue.shared.wasStartedFromFinder = true }
        JobQueue.shared.open(urls)
    }

    /// Previews are copies, so don't leave them lying around.
    @MainActor func applicationWillTerminate(_ notification: Notification) { BrowserWindows.shared.closeAll() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let queue = JobQueue.shared, browsers = BrowserWindows.shared
        guard queue.hasUnfinished || browsers.isSaving else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Stop and quit?"
        alert.informativeText = "Walnut is still working. Anything unfinished will be removed. Your original files won’t be changed."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else {
            // The window may have been closed to get here.
            if queue.hasUnfinished { showMainWindow() }
            return .terminateCancel
        }
        queue.cancelAll()
        browsers.cancelAll()
        // Give each one a moment to delete its temporary folder.
        Task { @MainActor in
            for _ in 0..<200 where queue.hasUnfinished || browsers.isSaving { try? await Task.sleep(nanoseconds: 50_000_000) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
