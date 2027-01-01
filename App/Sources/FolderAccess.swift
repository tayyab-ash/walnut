import AppKit

/// Gets permission to write to folders. The sandbox lets Walnut read an
/// archive the user opened, but not touch the folder around it, so we ask once
/// per folder and keep a bookmark of the answer.
@MainActor
final class FolderAccess {
    static let shared = FolderAccess()

    enum Purpose { case extract, create, trash }

    private let key = "folderBookmarks"
    private let defaults: UserDefaults
    /// Folders we have opened this session. Kept open until Walnut quits.
    private var opened: [String: URL] = [:]
    /// Requests line up, so two archives in one folder cause one question.
    private var lastRequest: Task<URL?, Never>?
    /// Every answer given so far. One answer covers all archives that were
    /// already waiting for the same folder, whether it was yes, no or "use this
    /// other folder".
    private var answers: [(folder: String, result: URL?)] = []

    /// Shows the panel. Replaceable for tests.
    private var ask: (URL, Purpose) async -> URL? = { _, _ in nil }

    init(defaults: UserDefaults = .standard, ask: ((URL, Purpose) async -> URL?)? = nil) {
        self.defaults = defaults
        self.ask = ask ?? { [unowned self] in await self.showPanel(for: $0, purpose: $1) }
    }

    /// True if the folder certainly doesn't exist. The sandbox can hide that.
    func isMissing(_ folder: URL) -> Bool {
        var info = stat()
        if stat(folder.path, &info) == 0 { return false }
        if errno == ENOENT || errno == ENOTDIR { return true }
        guard let data = (defaults.dictionary(forKey: key) as? [String: Data])?[folder.standardizedFileURL.path] else { return false }
        var stale = false
        let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
        return url == nil
    }

    /// Folders the user has allowed so far.
    var allowedFolders: [String] { (defaults.dictionary(forKey: key) ?? [:]).keys.sorted() }

    func forgetAll() {
        defaults.removeObject(forKey: key)
        opened.values.forEach { $0.stopAccessingSecurityScopedResource() }
        opened = [:]
    }

    /// Returns a folder we may write to: usually `folder`, or another one if
    /// that's what the user picked. Nil if they cancelled.
    func request(_ folder: URL, for purpose: Purpose) async -> URL? {
        if canWrite(to: folder) { return folder }
        let previous = lastRequest, answersBefore = answers.count
        let task = Task { () -> URL? in
            _ = await previous?.value
            if self.canWrite(to: folder) { return folder }
            if purpose != .trash, let answer = self.answers[answersBefore...].last(where: { $0.folder == folder.path }) { return answer.result }
            let result = await self.ask(folder, purpose)
            self.answers.append((folder.path, result))
            return result
        }
        lastRequest = task
        return await task.value
    }

    func canWrite(to folder: URL) -> Bool {
        if access(folder.path, W_OK) == 0 { return true }
        // A read-only disk can't be fixed by asking.
        if (try? folder.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true { return true }
        return restore(covering: folder) && access(folder.path, W_OK) == 0
    }

    /// Remembers a folder the user picked in an open panel.
    func remember(_ folder: URL) {
        guard let data = try? folder.bookmarkData(options: .withSecurityScope) else { return }
        var bookmarks = defaults.dictionary(forKey: key) as? [String: Data] ?? [:]
        bookmarks[folder.standardizedFileURL.path] = data
        defaults.set(bookmarks, forKey: key)
    }

    /// Opens a saved bookmark for this folder or any folder above it.
    private func restore(covering folder: URL) -> Bool {
        var bookmarks = defaults.dictionary(forKey: key) as? [String: Data] ?? [:]
        var path = folder.standardizedFileURL.path
        while true {
            if opened[path] != nil { return true }
            if let data = bookmarks[path] {
                var stale = false
                if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
                   url.startAccessingSecurityScopedResource() {
                    // The bookmark follows a folder that was renamed or moved.
                    if url.standardizedFileURL.path == path {
                        opened[path] = url
                        if stale { remember(url) }
                        return true
                    }
                    url.stopAccessingSecurityScopedResource()
                }
                bookmarks[path] = nil
                defaults.set(bookmarks, forKey: key)
            }
            if path == "/" { return false }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    private func showPanel(for folder: URL, purpose: Purpose) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        let name = FileManager.default.displayName(atPath: folder.path)
        switch purpose {
        case .extract, .create:
            panel.message = "macOS needs your permission before Walnut can save files in “\(name)”. Click Allow, or choose another folder."
        case .trash:
            panel.message = "macOS needs your permission before Walnut can move archives in “\(name)” to the Trash."
        }
        panel.prompt = "Allow"
        NSApp.activate(ignoringOtherApps: true)
        let response = await withCheckedContinuation { done in panel.begin { done.resume(returning: $0) } }
        guard response == .OK, let url = panel.url else { return nil }
        remember(url)
        // If they allowed a folder higher up, still extract where we meant to.
        let isAbove = (folder.standardizedFileURL.path + "/").hasPrefix(url.standardizedFileURL.path + "/")
        return isAbove || url.path == "/" ? folder : url
    }
}
