import AppKit
import WalnutCore

/// One archive being looked at: its contents, and anything being taken out.
@MainActor
final class ArchiveBrowser: ObservableObject {
    enum State {
        case reading(Double)
        case ready(ArchiveCatalog)
        case failed(ExtractionError)
    }

    /// What's being done right now.
    struct Activity: Equatable {
        var title: String
        var progress = ExtractionProgress()
        /// False for a preview, which nobody minds losing.
        var isSaving: Bool
    }

    /// How the last thing went.
    struct Outcome: Equatable {
        var text: String
        var failed = false
        var items: [URL] = []
    }

    let archive: URL
    var name: String { archive.lastPathComponent }

    @Published private(set) var state = State.reading(0)
    @Published private(set) var question: ExtractionQuestion?
    @Published private(set) var activity: Activity?
    @Published private(set) var outcome: Outcome?
    @Published var selected: [ArchiveNode] = []
    /// Items whose name contains the search text, or nil when not searching.
    @Published private(set) var matches: [ArchiveNode]?

    private let limits: ExtractionLimits
    /// Kept in memory until the window closes, or every file would ask again.
    private var password: String?
    private var pendingAnswer: ((ExtractionAnswer) -> Void)?
    private var cancelTask: (() -> Void)?
    /// Everything happens one after the other.
    private var lastWork: Task<Void, Never>?
    private var isClosed = false
    private var isCancelling = false
    private let previewsFolder: URL
    private var previews: HoldingFolder?
    private var previewFiles: [ObjectIdentifier: URL] = [:]
    private var searching: Task<Void, Never>?

    /// Where previews go: Walnut's own folder, out of reach of other apps.
    nonisolated static let previewsFolder = FileManager.default.temporaryDirectory.appendingPathComponent("Previews")
    private static let workQueue = DispatchQueue(label: "Walnut.browse", qos: .userInitiated, attributes: .concurrent)

    init(archive: URL, limits: ExtractionLimits = ExtractionLimits(), previewsFolder: URL = ArchiveBrowser.previewsFolder) {
        self.archive = archive
        self.limits = limits
        self.previewsFolder = previewsFolder
    }

    var catalog: ArchiveCatalog? {
        if case .ready(let catalog) = state { return catalog }
        return nil
    }

    var isSaving: Bool { activity?.isSaving == true || movesLeft > 0 }
    /// Dropped items on their way out of the holding folder.
    fileprivate var movesLeft = 0

    // MARK: Reading the contents

    func load() async {
        state = .reading(0)
        isCancelling = false
        let bridge = makeBridge { [weak self] in
            if case .reading = self?.state { self?.state = .reading($0.fraction) }
        }
        let task = ListingTask(archive: archive, delegate: bridge)
        cancelTask = task.cancel
        let result = await Self.run { try withExtendedLifetime(bridge) { try task.run() } }
        cancelTask = nil
        guard !isClosed else { return }
        switch result {
        case .success(let catalog):
            state = .ready(catalog)
            announce("\(name), \(Self.items(catalog.itemCount))")
        case .failure(let error):
            forgetPassword(after: error)
            state = .failed(error)
            if error != .cancelled { announce("\(name): \(error.errorDescription ?? "")") }
        }
    }

    func search(_ text: String) {
        searching?.cancel()
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let root = catalog?.root else {
            matches = nil
            return
        }
        searching = Task {
            // While typing, wait for the rest of the word.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .userInitiated) {
                root.descendants.filter { $0.name.localizedStandardContains(text) }
            }.value
            if !Task.isCancelled { matches = found }
        }
    }

    // MARK: Taking items out

    /// Saves items straight into a folder the user chose.
    func save(_ nodes: [ArchiveNode], to folder: URL) async {
        guard let catalog else { return }
        let selection = ArchiveSelection(nodes, from: catalog)
        switch await extract(selection, to: folder, title: "Extracting", isSaving: true) {
        case .success(let result):
            report(result, in: folder)
            if ExtractionSettings(defaults: .standard).revealWhenDone { showInFinder() }
        case .failure(let error): report(error)
        }
    }

    /// Extracts dragged items into a hidden folder beside the drop.
    fileprivate func extractDragged(_ selection: ArchiveSelection, beside target: URL) async -> Result<(HoldingFolder, SelectionResult), ExtractionError> {
        do {
            let holding = try HoldingFolder(beside: target, otherwise: FileManager.default.temporaryDirectory)
            switch await extract(selection, to: holding.url, title: "Copying", isSaving: true) {
            case .success(let result): return .success((holding, result))
            case .failure(let error):
                holding.discard()
                return .failure(error)
            }
        } catch {
            return .failure(Self.clarify(error))
        }
    }

    /// A temporary copy of a file, to show in Quick Look.
    func preview(_ node: ArchiveNode) async -> URL? {
        guard let catalog, node.kind == .file else { return nil }
        if let file = previewFiles[ObjectIdentifier(node)] { return file }
        // Only the newest one is of interest.
        if let activity, !activity.isSaving { cancel() }
        do {
            try FileManager.default.createDirectory(at: previewsFolder, withIntermediateDirectories: true)
            let holding = try previews ?? HoldingFolder(in: previewsFolder)
            previews = holding
            let folder = holding.url.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            switch await extract(ArchiveSelection([node], from: catalog), to: folder, title: "Preparing preview", isSaving: false) {
            case .success(let result):
                guard !isClosed, let file = result.items.first ?? nil else { return nil }
                previewFiles[ObjectIdentifier(node)] = file
                return file
            case .failure(let error): report(error)
            }
        } catch { report(Self.clarify(error)) }
        return nil
    }

    private func extract(
        _ selection: ArchiveSelection, to folder: URL, title: String, isSaving: Bool
    ) async -> Result<SelectionResult, ExtractionError> {
        let previous = lastWork
        let task = Task { () -> Result<SelectionResult, ExtractionError> in
            await previous?.value
            guard !isClosed else { return .failure(.cancelled) }
            outcome = nil
            let what = selection.nodes.count == 1 ? "“\(selection.nodes[0].name)”" : Self.items(selection.nodes.count)
            activity = Activity(title: "\(title) \(what)", isSaving: isSaving)
            let bridge = makeBridge { self.activity?.progress = $0 }
            isCancelling = false
            let work = ExtractionTask(archive: archive, destination: folder, delegate: bridge, limits: limits)
            cancelTask = work.cancel
            let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Taking files out of an archive")
            let result = await Self.run { try withExtendedLifetime(bridge) { try work.run(selection) } }
            ProcessInfo.processInfo.endActivity(awake)
            cancelTask = nil
            activity = nil
            if case .failure(let error) = result { forgetPassword(after: error) }
            return result
        }
        lastWork = Task { _ = await task.value }
        return await task.value
    }

    private static func run<T>(_ body: @escaping () throws -> T) async -> Result<T, ExtractionError> {
        await withCheckedContinuation { done in
            workQueue.async { done.resume(returning: Result(catching: body).mapError(clarify)) }
        }
    }

    nonisolated private static func clarify(_ error: Error) -> ExtractionError {
        error as? ExtractionError ?? .cannotRead(reason: error.localizedDescription)
    }

    // MARK: Telling the user

    fileprivate func report(_ result: SelectionResult, in folder: URL) {
        let saved = result.items.compactMap { $0 }
        let what = saved.count == 1 ? "“\(saved[0].lastPathComponent)”" : Self.items(saved.count)
        var text = "Saved \(what) in “\(FileManager.default.displayName(atPath: folder.path))”."
        if result.leftOutCount > 0 {
            text += result.leftOutCount == 1 ? " 1 link to something else was left out." : " \(result.leftOutCount) links to something else were left out."
        }
        outcome = Outcome(text: text, items: saved)
        announce(text)
    }

    fileprivate func report(_ error: ExtractionError) {
        guard error != .cancelled, !isClosed else { return }
        outcome = Outcome(text: [error.errorDescription, error.failureReason].compactMap { $0 }.joined(separator: ". "), failed: true)
        announce(error.errorDescription ?? "")
    }

    func showInFinder() {
        if let items = outcome?.items, !items.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(items) }
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    static func items(_ count: Int) -> String { count == 1 ? "1 item" : "\(count.formatted()) items" }

    // MARK: Questions

    private func makeBridge(update: @escaping @MainActor (ExtractionProgress) -> Void) -> ExtractionBridge {
        ExtractionBridge(update: update) { [weak self] question, reply in
            guard let self, !self.isClosed, !self.isCancelling else { return reply(.stop) }
            if case .password(previousWasWrong: false) = question, let password = self.password { return reply(.password(password)) }
            self.pendingAnswer = reply
            self.question = question
            // After a drop, Finder is in front.
            NSApp.activate(ignoringOtherApps: true)
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func answer(_ answer: ExtractionAnswer) {
        if case .password(let text) = answer { password = text }
        question = nil
        pendingAnswer?(answer)
        pendingAnswer = nil
    }

    private func forgetPassword(after error: ExtractionError) {
        if error == .wrongPassword || error == .wrongPasswordOrDamaged { password = nil }
    }

    // MARK: Stopping

    func cancel() {
        isCancelling = true
        cancelTask?()
        answer(.stop)
    }

    /// The window is gone. Nothing of the archive stays behind, even if macOS
    /// holds on to the closed window, as it can with the active app's.
    func close() {
        if catalog != nil { state = .reading(0) }
        selected = []
        matches = nil
        outcome = nil
        isClosed = true
        searching?.cancel()
        cancel()
        password = nil
        previewFiles = [:]
        previews?.discard()
        previews = nil
    }
}

/// Items dragged out together. They leave the archive in one go, at the first
/// drop, because in many archives each one would mean starting from the front.
@MainActor
final class DragSession {
    private let browser: ArchiveBrowser
    private let selection: ArchiveSelection
    private var extraction: Task<Result<(HoldingFolder, SelectionResult), ExtractionError>, Never>?
    private var waiting: Int
    private var saved: [URL] = []

    init?(_ nodes: [ArchiveNode], from browser: ArchiveBrowser) {
        guard let catalog = browser.catalog, !nodes.isEmpty else { return nil }
        self.browser = browser
        selection = ArchiveSelection(nodes, from: catalog)
        waiting = selection.nodes.count
    }

    /// Puts one of the items where it was dropped.
    func save(_ node: ArchiveNode, to target: URL) async throws {
        let isFirst = extraction == nil
        let task = extraction ?? Task { await browser.extractDragged(selection, beside: target) }
        extraction = task
        let outcome = await task.value
        defer { waiting -= 1 }
        switch outcome {
        case .failure(let error):
            if isFirst { browser.report(error) }
            throw error == .cancelled ? CocoaError(.userCancelled) : error as Error
        case .success(let (holding, result)):
            defer { if waiting == 1 { holding.discard() } }
            guard let number = selection.nodes.firstIndex(where: { $0 === node }), let item = result.items[number] else {
                throw ExtractionError.linkLeadsAway(name: node.name)
            }
            browser.movesLeft += 1
            defer { browser.movesLeft -= 1 }
            do {
                // To another disk this is a copy, which can take a while.
                saved.append(try await Task.detached { try holding.move(item, to: target) }.value)
            } catch {
                browser.report(error as? ExtractionError ?? .cannotWrite(name: node.name, reason: error.localizedDescription))
                throw error
            }
            if waiting == 1 {
                browser.report(SelectionResult(items: saved, fileCount: result.fileCount, byteCount: result.byteCount,
                    renamedCount: result.renamedCount, leftOutCount: result.leftOutCount), in: target.deletingLastPathComponent())
            }
        }
    }
}
