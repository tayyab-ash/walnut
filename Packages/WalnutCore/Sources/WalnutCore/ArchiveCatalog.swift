import Foundation

/// An item in an archive, for showing to the user. Folders hold their contents.
public final class ArchiveNode: Sendable {
    public enum Kind: Sendable { case folder, file, link, special }

    public let name: String
    public let kind: Kind
    /// Inside the archive. Empty for the top level.
    public let path: [String]
    /// For a folder, everything in it together.
    public let size: Int64
    public let modified: Date?
    public let isEncrypted: Bool
    public let children: [ArchiveNode]
    /// The entries this stands for: none if a folder is only implied by what's
    /// in it, and more than one if the archive lists a folder twice.
    let indices: [Int]

    fileprivate init(_ draft: Draft) {
        name = draft.path.last ?? ""
        kind = draft.kind
        path = draft.path
        modified = draft.modified
        indices = draft.indices
        children = draft.children.map(ArchiveNode.init)
        if draft.kind == .folder {
            // Sizes are only claims, so they may not even add up.
            size = children.reduce(0) { $0.addingReportingOverflow($1.size).overflow ? .max : $0 + $1.size }
            isEncrypted = false
        } else {
            size = draft.size
            isEncrypted = draft.isEncrypted
        }
    }

    /// Every item below this one.
    public var descendants: [ArchiveNode] { children.flatMap { [$0] + $0.descendants } }

    fileprivate final class Draft {
        let path: [String]
        let kind: Kind
        var size: Int64 = 0
        var modified: Date?
        var isEncrypted = false
        var indices: [Int] = []
        var children: [Draft] = []
        var folders: [String: Draft] = [:]

        init(path: [String], kind: Kind) {
            self.path = path
            self.kind = kind
        }

        func folder(_ name: String) -> Draft {
            if let found = folders[name] { return found }
            let new = Draft(path: path + [name], kind: .folder)
            folders[name] = new
            children.append(new)
            return new
        }
    }
}

/// Tells whether a file is still the one that was listed.
struct ArchiveIdentity: Equatable, Sendable {
    let device: dev_t, inode: ino_t, size: off_t, seconds: Int, nanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }
}

/// What an archive holds.
public final class ArchiveCatalog: Sendable {
    public let archive: URL
    /// The top level.
    public let root: ArchiveNode
    public let itemCount: Int
    let identity: ArchiveIdentity
    /// For each hard link, the entry with the actual contents.
    let hardlinkSources: [Int: Int]

    /// More would take a lot of memory, and nobody can look through them.
    static let maxItems = 1_000_000

    fileprivate init(archive: URL, identity: ArchiveIdentity, sink: CatalogSink) {
        self.archive = archive
        self.identity = identity
        root = ArchiveNode(sink.root)
        itemCount = sink.count
        hardlinkSources = sink.hardlinkSources
    }

    /// 7-Zip for 7z and RAR: it can list them and reach single files without
    /// decoding everything in front.
    static func extractor(for archive: URL) -> ArchiveExtractor {
        let sevenZip = SevenZipExtractor()
        return sevenZip.canExtract(archive) ? sevenZip : LibarchiveExtractor()
    }
}

/// Reads what an archive holds.
public final class ListingTask: @unchecked Sendable {
    private let archive: URL
    private weak var delegate: ExtractionDelegate?
    private let maxItems: Int
    private let lock = NSLock()
    private var cancelled = false

    public convenience init(archive: URL, delegate: ExtractionDelegate?) {
        self.init(archive: archive, delegate: delegate, maxItems: ArchiveCatalog.maxItems)
    }

    init(archive: URL, delegate: ExtractionDelegate?, maxItems: Int) {
        self.archive = archive
        self.delegate = delegate
        self.maxItems = maxItems
    }

    /// Safe to call from any thread, any number of times.
    public func cancel() { lock.withLock { cancelled = true } }

    /// Blocks, so never call it on the main thread. A TAR.GZ has no list of
    /// its contents, so all of it has to be read.
    public func run() throws -> ArchiveCatalog {
        let identity = try identify()
        guard !ArchiveFormat.isSplit(archive) else { throw ExtractionError.splitArchive }
        let sink = CatalogSink(
            maxItems: maxItems, isCancelled: { [unowned self] in lock.withLock { cancelled } },
            onProgress: { [weak delegate] in
                var progress = ExtractionProgress()
                progress.fraction = $0
                delegate?.extractionDidProgress(progress)
            })
        try ArchiveCatalog.extractor(for: archive).list(archive, into: sink) { [weak delegate] in
            delegate?.extractionNeedsPassword(previousWasWrong: $0)
        }
        guard try identify() == identity else { throw ExtractionError.archiveChanged }
        return ArchiveCatalog(archive: archive, identity: identity, sink: sink)
    }

    private func identify() throws -> ArchiveIdentity {
        // Opening also tells whether it may be read.
        let fd = open(archive.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw ExtractionError.opening(archive, errno: errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ExtractionError.unsupportedFormat }
        return ArchiveIdentity(info)
    }
}

/// Collects entries into a tree, and never takes their data. An unsafe path is
/// an error here too, so nobody gets to browse an archive that is an attack.
private final class CatalogSink: EntrySink {
    let root = ArchiveNode.Draft(path: [], kind: .folder)
    private(set) var count = 0
    private(set) var hardlinkSources: [Int: Int] = [:]
    /// The last file with each path, for resolving hard links.
    private var files: [EntryPath: (index: Int, draft: ArchiveNode.Draft)] = [:]

    private let maxItems: Int
    private let isCancelled: () -> Bool
    private let onProgress: (Double) -> Void
    private var lastReport = DispatchTime(uptimeNanoseconds: 0)

    init(maxItems: Int, isCancelled: @escaping () -> Bool, onProgress: @escaping (Double) -> Void) {
        self.maxItems = maxItems
        self.isCancelled = isCancelled
        self.onProgress = onProgress
    }

    func checkCancellation() throws {
        if isCancelled() { throw ExtractionError.cancelled }
    }

    func begin(_ entry: ArchiveEntry) throws -> Bool {
        try checkCancellation()
        let path = try EntryPath(entry.path)
        // The archive's own top folder ("./").
        guard !path.components.isEmpty else { return false }
        count += 1
        guard count <= maxItems else { throw ExtractionError.tooManyItems }

        let parent = path.parent.reduce(root) { $0.folder($1) }
        if entry.kind == .directory {
            let folder = parent.folder(path.name)
            folder.indices.append(entry.index)
            folder.modified = entry.modified ?? folder.modified
            return false
        }

        var item = ArchiveNode.Draft(path: path.components, kind: .file)
        item.size = entry.declaredSize ?? 0
        switch entry.kind {
        case .symlink: item = ArchiveNode.Draft(path: path.components, kind: .link)
        case .special: item = ArchiveNode.Draft(path: path.components, kind: .special)
        case .hardlink(let target):
            // To the user this is a file like any other.
            if let source = files[try EntryPath(target)] {
                hardlinkSources[entry.index] = hardlinkSources[source.index] ?? source.index
                item = ArchiveNode.Draft(path: path.components, kind: source.draft.kind)
                item.size = source.draft.size
                item.isEncrypted = source.draft.isEncrypted
            }
        case .file, .directory: break
        }
        item.modified = entry.modified
        item.isEncrypted = item.isEncrypted || entry.isEncrypted
        item.indices = [entry.index]
        files[path] = (entry.index, item)
        parent.children.append(item)
        return false
    }

    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws {}
    func finishEntry() throws {}
    func discardEntry() throws {}

    func report(fractionRead: Double) {
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds - lastReport.uptimeNanoseconds > 100_000_000 else { return }
        lastReport = now
        onProgress(fractionRead)
    }
}
