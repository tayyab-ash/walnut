import Foundation

public struct ExtractionProgress: Sendable, Equatable {
    /// 0 to 1, measured by how much of the archive has been read.
    public var fraction = 0.0
    public var currentFile = ""
    public var bytesWritten: Int64 = 0
    public init() {}
}

public struct ExtractionResult: Sendable, Equatable {
    public let folder: URL
    public let fileCount: Int
    public let byteCount: Int64
    /// Items saved under a new name because the archive had two with the same name.
    public let renamedCount: Int
}

/// What came out when only some items were extracted.
public struct SelectionResult: Sendable, Equatable {
    /// In the order they were chosen. Nil for an item that was left out.
    public let items: [URL?]
    public let fileCount: Int
    public let byteCount: Int64
    public let renamedCount: Int
    /// Special files, and links that would have led out of the item they are in.
    public let leftOutCount: Int

    public init(items: [URL?], fileCount: Int, byteCount: Int64, renamedCount: Int, leftOutCount: Int) {
        self.items = items
        self.fileCount = fileCount
        self.byteCount = byteCount
        self.renamedCount = renamedCount
        self.leftOutCount = leftOutCount
    }
}

/// Answers questions during an extraction. Called on the extraction's thread,
/// which waits for the answer.
public protocol ExtractionDelegate: AnyObject, Sendable {
    func extractionDidProgress(_ progress: ExtractionProgress)
    /// Return nil to cancel.
    func extractionNeedsPassword(previousWasWrong: Bool) -> String?
    /// Return false to cancel.
    func extractionShouldContinue(_ output: LargeOutput) -> Bool
}

/// Extracts one archive into a new folder inside `destination`.
public final class ExtractionTask: @unchecked Sendable {
    private let archive: URL
    private let destination: URL
    private let extractors: [ArchiveExtractor]
    private let limits: ExtractionLimits
    private let skipsSingleFolder: Bool
    private weak var delegate: ExtractionDelegate?

    private let lock = NSLock()
    private var cancelled = false

    public init(
        archive: URL, destination: URL, delegate: ExtractionDelegate?,
        limits: ExtractionLimits = ExtractionLimits(), skipsSingleFolder: Bool = false,
        extractors: [ArchiveExtractor] = [LibarchiveExtractor(), SevenZipExtractor()]
    ) {
        self.archive = archive
        self.destination = destination
        self.delegate = delegate
        self.limits = limits
        self.skipsSingleFolder = skipsSingleFolder
        self.extractors = extractors
    }

    /// Safe to call from any thread, any number of times.
    public func cancel() {
        lock.withLock { cancelled = true }
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    /// Extracts everything. Blocks, so never call it on the main thread.
    public func run() throws -> ExtractionResult {
        let (size, quarantine) = try inspectArchive()
        guard !ArchiveFormat.isSplit(archive) else { throw ExtractionError.splitArchive }
        let candidates = extractors.filter { $0.canExtract(archive) }
        for (index, extractor) in candidates.enumerated() {
            do {
                return try run(extractor, size: size, quarantine: quarantine, only: nil, sink: { $0 }) { staging in
                    let folder = try staging.moveIntoPlace(named: ArchiveFormat.folderName(for: archive), skipsSingleFolder: skipsSingleFolder)
                    return ExtractionResult(
                        folder: folder, fileCount: staging.fileCount,
                        byteCount: staging.byteCount, renamedCount: staging.renamedCount)
                }
            } catch let error as ExtractionError where error.isLimitOfDecoder && index + 1 < candidates.count {
                continue
            }
        }
        throw ExtractionError.unsupportedFormat
    }

    /// Extracts only some items, straight into the destination. Blocks too.
    public func run(_ selection: ArchiveSelection) throws -> SelectionResult {
        let (size, quarantine) = try inspectArchive(expecting: selection.catalog.identity)
        let extractor = ArchiveCatalog.extractor(for: archive)
        return try run(
            extractor, size: size, quarantine: quarantine, only: selection.indices, keepsItemsApart: true,
            sink: { SelectionSink(selection, into: $0) }
        ) { staging in
            let items = try staging.moveItemsIntoPlace(named: selection.nodes.map(\.name))
            if items.isEmpty, let first = selection.nodes.first {
                throw first.kind == .special
                    ? ExtractionError.unsupportedFeature("“\(first.name)” is a device or another special file, which can’t be saved.")
                    : ExtractionError.linkLeadsAway(name: first.name)
            }
            return SelectionResult(
                items: selection.nodes.indices.map { items[$0] }, fileCount: staging.fileCount,
                byteCount: staging.byteCount, renamedCount: staging.renamedCount, leftOutCount: staging.leftOutCount)
        }
    }

    /// Starts over when a password turns out to be wrong only after data was written.
    private func run<Result>(
        _ extractor: ArchiveExtractor, size: Int64, quarantine: Quarantine?, only wanted: Set<Int>?, keepsItemsApart: Bool = false,
        sink: (StagingArea) -> EntrySink, finish: (StagingArea) throws -> Result
    ) throws -> Result {
        // Kept in memory for this run only, to notice a repeated answer.
        var lastPassword: String?
        var retrying = false
        while true {
            let attempt = Attempt(size: size, quarantine: quarantine)
            do {
                let staging = try makeStaging(attempt, keepsItemsApart: keepsItemsApart)
                do {
                    try extractor.extract(archive, only: wanted, into: sink(staging)) { previousWasWrong in
                        let wrong = previousWasWrong || retrying
                        let answer = self.delegate?.extractionNeedsPassword(previousWasWrong: wrong)
                        attempt.repeatedPassword = wrong && answer != nil && answer == lastPassword
                        lastPassword = answer
                        retrying = false
                        return answer
                    }
                    return try finish(staging)
                } catch {
                    staging.discard()
                    throw error
                }
            } catch ExtractionError.wrongPasswordOrDamaged where lastPassword != nil && !isCancelled && !attempt.repeatedPassword {
                retrying = true
            }
        }
    }

    private final class Attempt {
        let size: Int64
        let quarantine: Quarantine?
        var repeatedPassword = false
        init(size: Int64, quarantine: Quarantine?) {
            self.size = size
            self.quarantine = quarantine
        }
    }

    private func makeStaging(_ attempt: Attempt, keepsItemsApart: Bool) throws -> StagingArea {
        let outputGuard = OutputGuard(limits: limits, archiveBytes: attempt.size, folder: destination) { [weak delegate] in
            delegate?.extractionShouldContinue($0) ?? false
        }
        try outputGuard.requireSpace(for: 0)

        var lastReport = DispatchTime(uptimeNanoseconds: 0)
        return try StagingArea(
            in: destination, quarantine: attempt.quarantine, outputGuard: outputGuard, keepsItemsApart: keepsItemsApart,
            isCancelled: { [unowned self] in isCancelled },
            onProgress: { [weak delegate] fraction, path, bytes in
                // Ten updates a second is plenty for a person.
                let now = DispatchTime.now()
                guard now.uptimeNanoseconds - lastReport.uptimeNanoseconds > 100_000_000 else { return }
                lastReport = now
                var progress = ExtractionProgress()
                progress.fraction = fraction
                progress.currentFile = path
                progress.bytesWritten = bytes
                delegate?.extractionDidProgress(progress)
            })
    }

    private func inspectArchive(expecting identity: ArchiveIdentity? = nil) throws -> (size: Int64, quarantine: Quarantine?) {
        let fd = open(archive.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw ExtractionError.opening(archive, errno: errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ExtractionError.unsupportedFormat }
        if let identity, identity != ArchiveIdentity(info) { throw ExtractionError.archiveChanged }
        return (Int64(info.st_size), Quarantine(copyingFrom: fd))
    }
}
