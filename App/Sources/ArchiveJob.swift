import AppKit
import WalnutCore

/// A new archive the user asked for.
struct NewArchive {
    var items: [URL]
    /// Without the extension.
    var name: String
    var folder: URL
    var options: ArchiveOptions
}

/// One archive in the list, being extracted or created.
@MainActor
final class ArchiveJob: ObservableObject, Identifiable {
    enum Status: Equatable {
        case waiting
        case needsAccess
        /// Extracting or creating.
        case working
        case needsPassword(previousWasWrong: Bool)
        case needsConfirmation(LargeOutput)
        case cancelling
        case finished(ExtractionResult)
        case created(CreationResult)
        case failed(ExtractionError)
        case cancelled
    }

    nonisolated let id = UUID()
    /// The archive to extract, or where the new one is meant to go.
    let archive: URL
    /// Nil when extracting.
    private var newArchive: NewArchive?
    let isCreating: Bool
    var name: String { archive.lastPathComponent }

    @Published private(set) var status = Status.waiting
    @Published private(set) var progress = ExtractionProgress()
    /// Something worth knowing about a successful extraction.
    @Published private(set) var note: String?

    /// Where the archive went, if it was moved to the Trash.
    private(set) var trashedArchive: URL?

    private var cancelTask: (() -> Void)?
    private var pendingAnswer: ((Answer) -> Void)?

    fileprivate enum Answer {
        case password(String)
        case proceed
        case stop
    }

    init(archive: URL) {
        self.archive = archive
        isCreating = false
    }

    init(creating new: NewArchive) {
        archive = new.folder.appendingPathComponent(new.name + "." + new.options.format.fileExtension)
        newArchive = new
        isCreating = true
    }

    var isDone: Bool {
        switch status {
        case .finished, .created, .failed, .cancelled: return true
        default: return false
        }
    }

    /// Using the disk, as opposed to waiting for its turn or for the user.
    var isBusy: Bool { status == .working || status == .cancelling }

    /// Stopped until the user replies.
    var needsAnswer: Bool {
        switch status {
        case .needsPassword, .needsConfirmation: return true
        default: return false
        }
    }

    /// The extracted folder or the new archive.
    var resultItem: URL? {
        switch status {
        case .finished(let result): return result.folder
        case .created(let result): return result.archive
        default: return nil
        }
    }

    // MARK: User actions

    func cancel() {
        switch status {
        case .finished, .created, .failed, .cancelled, .cancelling: return
        case .waiting, .needsAccess: status = .cancelled
        case .working, .needsPassword, .needsConfirmation:
            cancelTask?()
            status = .cancelling
            answer(.stop)
        }
    }

    func submit(password: String) {
        guard case .needsPassword = status else { return }
        status = .working
        answer(.password(password))
    }

    func continueLargeOutput() {
        guard case .needsConfirmation = status else { return }
        status = .working
        answer(.proceed)
    }

    func showInFinder() {
        if let item = resultItem { NSWorkspace.shared.activateFileViewerSelecting([item]) }
    }

    private func answer(_ answer: Answer) {
        pendingAnswer?(answer)
        pendingAnswer = nil
    }

    // MARK: Running

    private static let workQueue = DispatchQueue(label: "Walnut.extract", qos: .userInitiated, attributes: .concurrent)

    func start(settings: ExtractionSettings, access: FolderAccess) {
        guard status == .waiting else { return }
        status = .needsAccess
        Task {
            if let new = newArchive {
                newArchive = nil   // It can hold a password.
                await create(new, settings: settings, access: access)
            } else {
                await run(settings: settings, access: access)
            }
        }
    }

    private func run(settings: ExtractionSettings, access: FolderAccess) async {
        let scoped = archive.startAccessingSecurityScopedResource()
        defer { if scoped { archive.stopAccessingSecurityScopedResource() } }

        let wanted = settings.fixedFolder ?? archive.deletingLastPathComponent()
        if settings.fixedFolder != nil, access.isMissing(wanted) {
            finish(.failed(.destinationMissing(name: wanted.lastPathComponent)))
            return
        }
        let destination = await access.request(wanted, for: .extract)
        guard status == .needsAccess else { return }   // cancelled meanwhile
        guard let destination else {
            finish(.failed(.noPermission(path: FileManager.default.displayName(atPath: wanted.path))))
            return
        }

        status = .working
        let bridge = Bridge(job: self)
        let task = ExtractionTask(archive: archive, destination: destination, delegate: bridge,
            limits: settings.limits, skipsSingleFolder: settings.skipsSingleFolder)
        cancelTask = task.cancel
        let outcome: Result<ExtractionResult, Error> = await withCheckedContinuation { done in
            Self.workQueue.async {
                done.resume(returning: Result { try withExtendedLifetime(bridge) { try task.run() } })
            }
        }
        cancelTask = nil
        pendingAnswer = nil

        switch outcome {
        case .success(let result):
            var notes: [String] = []
            if result.renamedCount > 0 {
                notes.append(result.renamedCount == 1
                    ? "1 item was renamed to avoid a duplicate name"
                    : "\(result.renamedCount) items were renamed to avoid duplicate names")
            }
            if settings.trashWhenDone, !(await moveArchiveToTrash(access: access)) {
                notes.append("the archive couldn’t be moved to the Trash")
            }
            note = notes.isEmpty ? nil : notes.joined(separator: "; ").capitalizedFirst + "."
            finish(.finished(result))
            if settings.revealWhenDone { showInFinder() }
        case .failure(ExtractionError.cancelled):
            finish(.cancelled)
        case .failure(let error):
            finish(.failed(error as? ExtractionError ?? .cannotRead(reason: error.localizedDescription)))
        }
    }

    private func create(_ new: NewArchive, settings: ExtractionSettings, access: FolderAccess) async {
        let scoped = new.items.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }

        let destination = await access.request(new.folder, for: .create)
        guard status == .needsAccess else { return }   // cancelled meanwhile
        guard let destination else {
            finish(.failed(.noPermission(path: FileManager.default.displayName(atPath: new.folder.path))))
            return
        }

        status = .working
        var options = new.options
        options.compression = settings.compression
        let task = CreationTask(
            items: new.items, destination: destination, name: new.name, options: options, limits: settings.limits
        ) { [weak self] progress in
            DispatchQueue.main.async { MainActor.assumeIsolatedCompat { self?.update(progress) } }
        }
        cancelTask = task.cancel
        let outcome: Result<CreationResult, Error> = await withCheckedContinuation { done in
            Self.workQueue.async { done.resume(returning: Result { try task.run() }) }
        }
        cancelTask = nil

        switch outcome {
        case .success(let result):
            if result.leftOutCount > 0 {
                note = result.leftOutCount == 1
                    ? "1 item was left out: a link to something outside, or a special file."
                    : "\(result.leftOutCount) items were left out: links to something outside, or special files."
            }
            finish(.created(result))
            if settings.revealWhenDone { showInFinder() }
        case .failure(ExtractionError.cancelled):
            finish(.cancelled)
        case .failure(let error):
            finish(.failed(error as? ExtractionError ?? .cannotCreate(reason: error.localizedDescription)))
        }
    }

    private func moveArchiveToTrash(access: FolderAccess) async -> Bool {
        func trash() -> Bool {
            var location: NSURL?
            guard (try? FileManager.default.trashItem(at: archive, resultingItemURL: &location)) != nil else { return false }
            trashedArchive = location as URL?
            return true
        }
        if trash() { return true }
        let folder = archive.deletingLastPathComponent()
        guard !access.canWrite(to: folder), await access.request(folder, for: .trash) == folder else { return false }
        return trash()
    }

    private func finish(_ status: Status) {
        self.status = status
        switch status {
        case .finished(let result): announce("\(name) extracted to \(result.folder.lastPathComponent)")
        case .created(let result): announce("\(result.archive.lastPathComponent) created")
        case .failed(let error): announce("\(name): \(error.errorDescription ?? "failed")")
        default: break
        }
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    // MARK: Questions from the extraction thread

    fileprivate func update(_ progress: ExtractionProgress) {
        if !isDone { self.progress = progress }
    }

    fileprivate func ask(_ question: Status, reply: @escaping (Answer) -> Void) {
        guard status == .working else { return reply(.stop) }   // being cancelled
        pendingAnswer = reply
        status = question
        switch question {
        case .needsPassword(let wrong): announce(wrong ? "That password didn’t work for \(name). Try again." : "\(name) needs a password")
        default: announce("\(name) is unusually large. Continue?")
        }
        NSApp.requestUserAttention(.informationalRequest)
    }
}

/// Carries calls from the extraction thread to the main thread. Questions make
/// that thread wait until the user replies.
private final class Bridge: ExtractionDelegate, @unchecked Sendable {
    private weak var job: ArchiveJob?
    init(job: ArchiveJob) { self.job = job }

    func extractionDidProgress(_ progress: ExtractionProgress) {
        DispatchQueue.main.async { [job] in MainActor.assumeIsolatedCompat { job?.update(progress) } }
    }

    func extractionNeedsPassword(previousWasWrong: Bool) -> String? {
        guard case .password(let text) = wait(for: .needsPassword(previousWasWrong: previousWasWrong)) else { return nil }
        return text
    }

    func extractionShouldContinue(_ output: LargeOutput) -> Bool {
        if case .proceed = wait(for: .needsConfirmation(output)) { return true }
        return false
    }

    private func wait(for question: ArchiveJob.Status) -> ArchiveJob.Answer {
        let answered = DispatchSemaphore(value: 0)
        var result = ArchiveJob.Answer.stop
        DispatchQueue.main.async { [job] in
            MainActor.assumeIsolatedCompat {
                guard let job else { answered.signal(); return }
                job.ask(question) { result = $0; answered.signal() }
            }
        }
        answered.wait()
        return result
    }
}

extension MainActor {
    /// For code already on the main queue.
    static func assumeIsolatedCompat(_ body: @MainActor () -> Void) {
        MainActor.assumeIsolated(body)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
