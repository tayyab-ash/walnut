import Foundation

public struct CreationResult: Sendable, Equatable {
    public let archive: URL
    public let fileCount: Int
    public let sourceBytes: Int64
    public let archiveBytes: Int64
    /// Links to outside the archive, and things that aren't files.
    public let leftOutCount: Int
}

/// Packs files and folders into one new archive inside `destination`.
public final class CreationTask: @unchecked Sendable {
    private let items: [URL]
    private let destination: URL
    private let name: String
    private let options: ArchiveOptions
    private let limits: ExtractionLimits
    private let onProgress: @Sendable (ExtractionProgress) -> Void

    private let lock = NSLock()
    private var cancelled = false

    /// - Parameter name: without the extension. A number is added if it's taken.
    public init(items: [URL], destination: URL, name: String, options: ArchiveOptions,
                limits: ExtractionLimits = ExtractionLimits(),
                onProgress: @escaping @Sendable (ExtractionProgress) -> Void = { _ in }) {
        self.items = items
        self.destination = destination
        self.name = name
        self.options = options
        self.limits = limits
        self.onProgress = onProgress
    }

    /// Safe to call from any thread, any number of times.
    public func cancel() { lock.withLock { cancelled = true } }
    private var isCancelled: Bool { lock.withLock { cancelled } }

    /// The name suggested for an archive of these items.
    public static func suggestedName(for items: [URL]) -> String {
        guard items.count == 1, let item = items.first else { return "Archive" }
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory)
        let name = isDirectory.boolValue ? item.lastPathComponent : item.deletingPathExtension().lastPathComponent
        return cleanName(name) ?? "Archive"
    }

    /// Nil if nothing usable is left.
    public static func cleanName(_ name: String) -> String? {
        var name = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? nil : name
    }

    /// Does the work. Blocks, so never call it on the main thread.
    public func run() throws -> CreationResult {
        guard let name = Self.cleanName(name) else { throw ExtractionError.cannotCreate(reason: "The archive needs a name.") }
        guard options.password != "" else { throw ExtractionError.cannotCreate(reason: "The password is empty.") }
        guard options.password == nil || options.format.allowsPassword else {
            throw ExtractionError.cannotCreate(reason: "This format can’t have a password.")
        }
        let fileName = name + "." + options.format.fileExtension
        let tree = try SourceTree(items) { if self.isCancelled { throw ExtractionError.cancelled } }
        guard !tree.items.isEmpty else { throw ExtractionError.cannotCreate(reason: "There is nothing to put in it.") }

        let hasSpace = { [limits, destination] in limits.availableBytes(destination) > limits.reservedBytes }
        guard hasSpace() else { throw ExtractionError.diskFull }
        let work = try WorkFolder(in: destination)
        do {
            let file = work.url.appendingPathComponent("archive")
            let output = open(file.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw ExtractionError.writing(fileName, errno: errno) }
            defer { close(output) }

            var lastReport = DispatchTime(uptimeNanoseconds: 0)
            let session = BuildSession(
                tree: tree, output: output, outputName: fileName,
                isCancelled: { [unowned self] in isCancelled }, hasSpace: hasSpace,
                onProgress: { [onProgress] bytes, path in
                    let now = DispatchTime.now()
                    guard now.uptimeNanoseconds - lastReport.uptimeNanoseconds > 100_000_000 else { return }
                    lastReport = now
                    var progress = ExtractionProgress()
                    progress.fraction = tree.totalBytes > 0 ? min(1, Double(bytes) / Double(tree.totalBytes)) : 0
                    progress.currentFile = path
                    progress.bytesWritten = bytes
                    onProgress(progress)
                })
            let builder: ArchiveBuilder = options.format == .sevenZip ? SevenZipBuilder() : LibarchiveBuilder()
            try builder.build(session, options: options)
            if isCancelled { throw ExtractionError.cancelled }

            fchmod(output, 0o644)
            var info = stat()
            fstat(output, &info)
            let target = try work.move(file, isDirectory: false) { numberedName(name, $0) + "." + self.options.format.fileExtension }
            work.discard()
            return CreationResult(
                archive: target, fileCount: tree.items.filter { $0.kind != .directory }.count,
                sourceBytes: tree.totalBytes, archiveBytes: Int64(info.st_size), leftOutCount: tree.leftOut)
        } catch {
            work.discard()
            throw error
        }
    }
}
