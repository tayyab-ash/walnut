import Foundation

public struct ArchiveOptions: Sendable {
    public enum Format: String, CaseIterable, Sendable {
        case zip, sevenZip, tarGzip

        public var fileExtension: String {
            switch self {
            case .zip: return "zip"
            case .sevenZip: return "7z"
            case .tarGzip: return "tar.gz"
            }
        }
        public var allowsPassword: Bool { self != .tarGzip }
        public var canHideNames: Bool { self == .sevenZip }
    }

    public enum Compression: String, CaseIterable, Sendable { case fast, normal, smallest }

    public var format: Format
    public var compression: Compression
    /// Nil for no encryption. Never empty.
    public var password: String?
    /// Also encrypt the list of files. Only for 7z.
    public var hidesNames: Bool

    public init(format: Format, password: String? = nil, hidesNames: Bool = false, compression: Compression = .normal) {
        self.format = format
        self.compression = compression
        self.password = password
        self.hidesNames = hidesNames
    }
}

/// Encodes one kind of archive. Like `ArchiveExtractor`, it only encodes:
/// choosing files, and everything about the destination, happens elsewhere.
protocol ArchiveBuilder {
    func build(_ session: BuildSession, options: ArchiveOptions) throws
}

/// Hands source files to an encoder and takes the archive's bytes back.
/// Encoders may call it from several threads, though never two at once.
final class BuildSession: @unchecked Sendable {
    let tree: SourceTree
    private let output: Int32
    private let outputName: String
    private let isCancelled: () -> Bool
    private let onProgress: (_ bytesRead: Int64, _ path: String) -> Void
    private let hasSpace: () -> Bool

    private let lock = NSLock()
    private var firstFailure: Error?
    private var openFiles: [Int32: (index: Int, remaining: Int64)] = [:]
    private var bytesRead: Int64 = 0
    private var nextSpaceCheck: Int64 = 0
    private var bytesWritten: Int64 = 0

    init(tree: SourceTree, output: Int32, outputName: String, isCancelled: @escaping () -> Bool,
         hasSpace: @escaping () -> Bool, onProgress: @escaping (Int64, String) -> Void) {
        self.tree = tree
        self.output = output
        self.outputName = outputName
        self.isCancelled = isCancelled
        self.hasSpace = hasSpace
        self.onProgress = onProgress
    }

    deinit { openFiles.keys.forEach { close($0) } }

    /// The first thing that went wrong. C encoders can't pass errors along.
    var failure: Error? { lock.withLock { firstFailure } }

    /// Runs code that may throw, and keeps the error for later.
    func attempt(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            lock.withLock { firstFailure = firstFailure ?? error }
            return false
        }
    }

    func checkCancellation() throws {
        if isCancelled() { throw ExtractionError.cancelled }
    }

    // MARK: Reading

    func openFile(_ index: Int) throws -> Int32 {
        try checkCancellation()
        let item = tree.items[index]
        let name = (item.path as NSString).lastPathComponent
        let fd = open(item.location, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ExtractionError.adding(name, errno: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw Self.changed(name)
        }
        lock.withLock {
            openFiles[fd] = (index, item.size)
            onProgress(bytesRead, item.path)
        }
        return fd
    }

    /// Returns 0 at the end. Reads exactly as many bytes as the file had when
    /// it was listed, because archive headers are written before the contents.
    func read(_ fd: Int32, into buffer: UnsafeMutableRawPointer, count: Int) throws -> Int {
        try checkCancellation()
        guard let (index, remaining) = lock.withLock({ openFiles[fd] }) else { throw ExtractionError.cannotCreate(reason: "Internal error.") }
        if remaining == 0 { return 0 }
        let item = tree.items[index]
        let name = (item.path as NSString).lastPathComponent
        var got: Int
        repeat { got = Darwin.read(fd, buffer, Int(min(Int64(count), remaining))) } while got < 0 && errno == EINTR
        guard got >= 0 else { throw ExtractionError.adding(name, errno: errno) }
        guard got > 0 else { throw Self.changed(name) }
        lock.withLock {
            openFiles[fd] = (index, remaining - Int64(got))
            bytesRead += Int64(got)
            onProgress(bytesRead, item.path)
        }
        return got
    }

    func closeFile(_ fd: Int32) {
        if lock.withLock({ openFiles.removeValue(forKey: fd) }) != nil { close(fd) }
    }

    private static func changed(_ name: String) -> ExtractionError {
        .cannotAdd(name: name, reason: "It changed while the archive was being created. Try again.")
    }

    // MARK: Writing

    func write(_ data: UnsafeRawPointer, count: Int) throws {
        try checkCancellation()
        bytesWritten += Int64(count)
        if bytesWritten >= nextSpaceCheck {
            guard hasSpace() else { throw ExtractionError.diskFull }
            nextSpaceCheck = bytesWritten + 64 << 20
        }
        var done = 0
        while done < count {
            let written = Darwin.write(output, data + done, count - done)
            if written < 0 {
                if errno == EINTR { continue }
                throw ExtractionError.writing(outputName, errno: errno)
            }
            done += written
        }
    }

    func seek(_ offset: Int64, _ whence: Int32) throws -> Int64 {
        let position = lseek(output, off_t(offset), whence)
        guard position >= 0 else { throw ExtractionError.writing(outputName, errno: errno) }
        return Int64(position)
    }

    func setSize(_ size: Int64) throws {
        guard ftruncate(output, off_t(size)) == 0 else { throw ExtractionError.writing(outputName, errno: errno) }
    }
}
