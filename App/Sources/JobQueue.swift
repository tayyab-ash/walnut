import AppKit
import Combine
import WalnutCore

/// The list of archives. Runs two at a time; ones waiting for the user don't
/// hold up the rest.
@MainActor
final class JobQueue: ObservableObject {
    static let shared = JobQueue()
    private static let maxBusy = 2

    @Published private(set) var jobs: [ArchiveJob] = []
    /// Set while the New Archive window is open.
    @Published var draft: NewArchiveDraft?
    private let access: FolderAccess
    private let settings: () -> ExtractionSettings
    private var observers: [ArchiveJob.ID: AnyCancellable] = [:]
    /// Held while working, so the Mac doesn't go to sleep halfway.
    private var activity: NSObjectProtocol?
    private var wasUnfinished = false
    /// Replaceable for tests.
    var playSound: () -> Void = { NSSound(named: "Glass")?.play() }
    var quit: () -> Void = { NSApp.terminate(nil) }

    init(access: FolderAccess? = nil, settings: @escaping () -> ExtractionSettings = { ExtractionSettings(defaults: .standard) }) {
        self.access = access ?? .shared
        self.settings = settings
    }

    var hasUnfinished: Bool { jobs.contains { !$0.isDone } }
    var hasFinished: Bool { jobs.contains(where: \.isDone) }

    /// For dropped and opened files: extracts archives, and offers to compress
    /// anything else. A mix is compressed together.
    func open(_ urls: [URL]) {
        let urls = urls.filter(\.isFileURL)
        guard !urls.isEmpty else { return }
        if urls.allSatisfy(ArchiveFormat.looksLikeArchive) { add(urls) } else { compress(urls) }
    }

    /// Opens the New Archive window, or adds to it if it's already open.
    func compress(_ urls: [URL]) {
        if let draft { draft.items += urls.filter { !draft.items.contains($0) } } else { draft = NewArchiveDraft(items: urls) }
    }

    func create(_ new: NewArchive) { append(ArchiveJob(creating: new)) }

    func add(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            // Opening the same archive twice by accident shouldn't extract it twice.
            guard !jobs.contains(where: { !$0.isDone && !$0.isCreating && $0.archive.standardizedFileURL == url.standardizedFileURL }) else { continue }
            append(ArchiveJob(archive: url))
        }
    }

    private func append(_ job: ArchiveJob) {
        observers[job.id] = job.$status.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.startNext()
            self?.updateActivity()
            self?.noticeTheEnd()
        }
        jobs.append(job)
        startNext()
    }

    var keepsMacAwake: Bool { activity != nil }

    private func updateActivity() {
        let isBusy = jobs.contains(where: \.isBusy)
        if isBusy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Working on archives")
        } else if !isBusy, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    /// Runs once each time the last unfinished archive is done.
    private func noticeTheEnd() {
        if hasUnfinished { wasUnfinished = true; return }
        guard wasUnfinished else { return }
        wasUnfinished = false
        let settings = settings()
        if settings.playsSound, jobs.contains(where: { $0.status != .cancelled }) { playSound() }
        guard settings.quitsWhenDone, everythingWentWell else { return }
        // Long enough to see that it worked, or to drop something else.
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !hasUnfinished, everythingWentWell, self.settings().quitsWhenDone { quit() }
        }
    }

    /// Nothing failed, was cancelled, or has a note the user should read.
    private var everythingWentWell: Bool {
        draft == nil && !jobs.isEmpty && jobs.allSatisfy { $0.resultItem != nil && $0.note == nil }
    }

    func remove(_ job: ArchiveJob) {
        guard job.isDone else { return }
        jobs.removeAll { $0.id == job.id }
        observers[job.id] = nil
    }

    func clearFinished() { jobs.filter(\.isDone).forEach(remove) }
    func cancelAll() { jobs.forEach { $0.cancel() } }

    private func startNext() {
        while jobs.filter({ $0.isBusy || $0.status == .needsAccess }).count < Self.maxBusy,
              let job = jobs.first(where: { $0.status == .waiting }) {
            job.start(settings: settings(), access: access)
        }
    }
}
