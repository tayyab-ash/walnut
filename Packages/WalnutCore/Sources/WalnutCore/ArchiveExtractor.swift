import Foundation

/// Reads one archive and feeds its entries to an `EntrySink`.
///
/// An extractor only decodes. It never touches the destination: path checks,
/// limits, quarantine and file creation all live in the sink, so every backend
/// (libarchive and 7-Zip today, others later) gets the same protection.
///
/// Extractors are tried in order. One that throws `encryptionUnsupported` or
/// `unsupportedFeature` hands over to the next.
public protocol ArchiveExtractor: Sendable {
    /// Whether this backend should be tried for the archive.
    func canExtract(_ archive: URL) -> Bool

    /// Decodes the archive. Blocks the calling thread.
    /// - Parameter wanted: the only entries the sink will accept, or nil for
    ///   all. Lets a backend skip work; the sink still turns away the rest.
    /// - Parameter password: called when an encrypted entry needs a password.
    ///   The argument is true when the previous password was wrong. Return nil to cancel.
    func extract(
        _ archive: URL,
        only wanted: Set<Int>?,
        into sink: EntrySink,
        password: (_ previousWasWrong: Bool) -> String?
    ) throws

    /// Describes every entry without decoding any data. Gives entries the same
    /// `index` as `extract`, and asks for a password only if the names are encrypted.
    func list(
        _ archive: URL,
        into sink: EntrySink,
        password: (_ previousWasWrong: Bool) -> String?
    ) throws
}

extension ArchiveExtractor {
    func extract(_ archive: URL, into sink: EntrySink, password: (Bool) -> String?) throws {
        try extract(archive, only: nil, into: sink, password: password)
    }
}

/// One entry as described by the archive. Nothing in here can be trusted.
public struct ArchiveEntry {
    public enum Kind: Equatable {
        case file
        case directory
        case symlink(target: String)
        /// `target` is the path of an earlier entry in the same archive.
        case hardlink(target: String)
        /// Devices, sockets and pipes.
        case special
    }

    /// Its position in the archive, counting every entry from 0.
    public var index: Int
    public var path: String
    public var kind: Kind
    /// The size the archive claims, if it claims one.
    public var declaredSize: Int64?
    public var permissions: UInt16
    public var modified: Date?
    public var isEncrypted: Bool

    public init(
        index: Int = 0, path: String, kind: Kind, declaredSize: Int64? = nil,
        permissions: UInt16 = 0o644, modified: Date? = nil, isEncrypted: Bool = false
    ) {
        self.index = index
        self.path = path
        self.kind = kind
        self.declaredSize = declaredSize
        self.permissions = permissions
        self.modified = modified
        self.isEncrypted = isEncrypted
    }
}

/// Receives decoded entries from an `ArchiveExtractor`.
public protocol EntrySink: AnyObject {
    /// Throws `ExtractionError.cancelled` once the user has cancelled.
    func checkCancellation() throws
    /// Starts an entry. Returns false if the sink does not want its data.
    func begin(_ entry: ArchiveEntry) throws -> Bool
    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws
    func finishEntry() throws
    /// Deletes the unfinished entry, so that it can be started again.
    func discardEntry() throws
    /// How much of the archive has been read, from 0 to 1.
    func report(fractionRead: Double)
    /// True once the rest of the archive is of no interest.
    var hasEverything: Bool { get }
}

extension EntrySink {
    var hasEverything: Bool { false }
}
