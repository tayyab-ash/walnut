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
    /// True when Finder started Walnut, by opening an archive or through the
    /// Compress with Walnut service. Walnut then does that job and goes away,
    /// unless the user starts using the window.
    var wasStartedFromFinder = false
    /// Replaceable for tests.
    var playSound: () -> Void = {
        // Loading it can take half a second, so not on the main thread.
        DispatchQueue.global(qos: .userInitiated).async { NSSound(named: "Glass")?.play() }
    }
    var hide: (Bool) -> Void = { $0 ? NSApp.hide(nil) : NSApp.unhide(nil) }
    var quit: () -> Void = { NSApp.terminate(nil) }
    var hasOtherWindows: () -> Bool = {
        // Settings, About or Help: the user is doing something else here.
        NSApp.windows.contains {
            $0.isVisible && $0.styleMask.contains(.titled) && !$0.isSheet && $0.identifier?.rawValue.contains("main") != true
        }
    }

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
        guard shouldQuit else { return }
        // Just long enough to see that it worked.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [self] in
            guard shouldQuit else { return }
            guard settings.playsSound else { return quit() }
            // The sound stops when the app does, so only look closed until it's over.
            hide(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                if shouldQuit { quit() } else { hide(false) }
            }
        }
    }

    private var shouldQuit: Bool {
        wasStartedFromFinder && !settings().staysOpen && !hasUnfinished && draft == nil && !hasOtherWindows()
            // Nothing failed or has a note that the user should read.
            && jobs.allSatisfy { $0.status == .cancelled || ($0.resultItem != nil && $0.note == nil) }
    }

    /// The user is working in the window, so it shouldn't close by itself.
    func userTookOver() { wasStartedFromFinder = false }

    /// The New Archive window closed. If that was Cancel, and Finder started
    /// Walnut for it, there is nothing left to do.
    func draftClosed() {
        if shouldQuit { quit() }
    }

    func remove(_ job: ArchiveJob) {
        guard job.isDone else { return }
        jobs.removeAll { $0.id == job.id }
        observers[job.id] = nil
        // Don't leave an empty window behind.
        if jobs.isEmpty, shouldQuit { quit() }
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
