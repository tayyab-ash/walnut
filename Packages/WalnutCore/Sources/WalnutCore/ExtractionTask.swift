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

    /// Does the work. Blocks, so never call it on the main thread.
    public func run() throws -> ExtractionResult {
        let (size, quarantine) = try inspectArchive()
        guard !ArchiveFormat.isSplit(archive) else { throw ExtractionError.splitArchive }
        let candidates = extractors.filter { $0.canExtract(archive) }
        for (index, extractor) in candidates.enumerated() {
            do {
                return try run(extractor, size: size, quarantine: quarantine)
            } catch let error as ExtractionError where error.isLimitOfDecoder && index + 1 < candidates.count {
                continue
            }
        }
        throw ExtractionError.unsupportedFormat
    }

    /// Starts over when a password turns out to be wrong only after data was written.
    private func run(_ extractor: ArchiveExtractor, size: Int64, quarantine: Quarantine?) throws -> ExtractionResult {
        // Kept in memory for this run only, to notice a repeated answer.
        var lastPassword: String?
        var retrying = false
        while true {
            let attempt = Attempt(size: size, quarantine: quarantine)
            do {
                return try run(attempt, with: extractor) { previousWasWrong in
                    let wrong = previousWasWrong || retrying
                    let answer = self.delegate?.extractionNeedsPassword(previousWasWrong: wrong)
                    attempt.repeatedPassword = wrong && answer != nil && answer == lastPassword
                    lastPassword = answer
                    retrying = false
                    return answer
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

    private func run(
        _ attempt: Attempt, with extractor: ArchiveExtractor, password: (Bool) -> String?
    ) throws -> ExtractionResult {
        let outputGuard = OutputGuard(limits: limits, archiveBytes: attempt.size, folder: destination) { [weak delegate] in
            delegate?.extractionShouldContinue($0) ?? false
        }
        try outputGuard.requireSpace(for: 0)

        var lastReport = DispatchTime(uptimeNanoseconds: 0)
        let staging = try StagingArea(
            in: destination, quarantine: attempt.quarantine, outputGuard: outputGuard,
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
        do {
            try extractor.extract(archive, into: staging, password: password)
            let folder = try staging.moveIntoPlace(named: ArchiveFormat.folderName(for: archive), skipsSingleFolder: skipsSingleFolder)
            return ExtractionResult(
                folder: folder, fileCount: staging.fileCount,
                byteCount: staging.byteCount, renamedCount: staging.renamedCount)
        } catch {
            staging.discard()
            throw error
        }
    }

    private func inspectArchive() throws -> (size: Int64, quarantine: Quarantine?) {
        let fd = open(archive.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw ExtractionError.opening(archive, errno: errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ExtractionError.unsupportedFormat }
        return (Int64(info.st_size), Quarantine(copyingFrom: fd))
    }
}
