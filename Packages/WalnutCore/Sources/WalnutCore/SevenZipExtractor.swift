import Foundation
import SevenZip

/// Decodes 7z and RAR using the bundled 7-Zip. Used when libarchive can't:
/// encrypted archives, solid RAR4, and RAR5 with large dictionaries.
public struct SevenZipExtractor: ArchiveExtractor {
    public init() {}

    public static var version: String { String(cString: w7z_version()) }

    public func canExtract(_ archive: URL) -> Bool { Self.format(of: archive) != nil }

    private static func format(of archive: URL) -> Int32? {
        switch ArchiveFormat.fromContents(of: archive) {
        case .sevenZip: return Int32(W7Z_FORMAT_7Z)
        case .rar:
            guard let handle = try? FileHandle(forReadingFrom: archive) else { return nil }
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: 7)).flatMap { $0 } ?? Data()
            return head.count == 7 && head[6] == 1 ? Int32(W7Z_FORMAT_RAR5) : Int32(W7Z_FORMAT_RAR4)
        default: return nil
        }
    }

    public func list(_ archive: URL, into sink: EntrySink, password: (Bool) -> String?) throws {
        try withSession(archive, sink, password) { try $0.list(format: $1) }
    }

    public func extract(_ archive: URL, only wanted: Set<Int>?, into sink: EntrySink, password: (Bool) -> String?) throws {
        try withSession(archive, sink, password) { try $0.run(format: $1, only: wanted) }
    }

    private func withSession(
        _ archive: URL, _ sink: EntrySink, _ password: (Bool) -> String?, _ body: (Session, Int32) throws -> Void
    ) throws {
        guard let format = Self.format(of: archive) else { throw ExtractionError.unsupportedFormat }
        // Names without Unicode information are converted using the thread's locale.
        let utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", nil)
        let previous = uselocale(utf8)
        defer {
            uselocale(previous)
            freelocale(utf8)
        }
        try withoutActuallyEscaping(password) { password in
            let session = try Session(archive, sink: sink, password: password)
            try withExtendedLifetime(session) { try body(session, format) }
        }
    }
}

private final class Session: ArchiveSource {
    private let password: (Bool) -> String?
    private let passwordText = SecretText()
    private var passwordWasWrong = false
    /// The answer that just failed, to notice when the user repeats it.
    private var failedPassword: String?
    private var currentPassword: String?

    init(_ url: URL, sink: EntrySink, password: @escaping (Bool) -> String?) throws {
        self.password = password
        try super.init(url, sink: sink)
    }

    func list(format: Int32) throws {
        var callbacks = makeCallbacks()
        let archive = try open(format, &callbacks)
        defer { w7z_close(archive) }
        for index in 0..<w7z_count(archive) {
            var entry: UnsafePointer<w7z_entry>?
            let result = w7z_describe(archive, index, &entry)
            guard result >= 0 else { throw ExtractionError.damaged }
            if let entry { _ = try sink.begin(Self.describe(entry.pointee)) }
        }
    }

    func run(format: Int32, only wanted: Set<Int>?) throws {
        var callbacks = makeCallbacks()
        let archive = try open(format, &callbacks)
        defer { w7z_close(archive) }

        let indices = wanted?.compactMap { UInt32(exactly: $0) }.sorted()
        var next: UInt32 = 0
        while true {
            try sink.checkCancellation()
            var failed = w7z_failure()
            let status: Int32
            if let indices {
                let rest = Array(indices.drop { $0 < next })
                status = w7z_extract_some(archive, rest, UInt32(rest.count), &failed)
            } else {
                status = w7z_extract(archive, next, &failed)
            }
            if status == W7Z_OK { return sink.report(fractionRead: 1) }
            if let failure { throw failure }

            let passwordSuspected = status == W7Z_WRONG_PASSWORD || (status == W7Z_DAMAGED && failed.encrypted != 0)
            guard passwordSuspected, currentPassword != nil else { throw error(for: status) }
            // Go on from the entry that failed, so finished files are kept and
            // archives with several passwords work.
            if failed.had_begun != 0 { try sink.discardEntry() }
            try rejectPassword(certain: status == W7Z_WRONG_PASSWORD)
            next = failed.index
        }
    }

    private func open(_ format: Int32, _ callbacks: inout w7z_callbacks) throws -> OpaquePointer {
        while true {
            try sink.checkCancellation()
            _ = seek(0, SEEK_SET)
            var status: Int32 = 0
            if let archive = w7z_open(format, &callbacks, &status) { return archive }
            if let failure { throw failure }
            // A password is asked for here only if the file names are encrypted too.
            guard currentPassword != nil, status != W7Z_UNSUPPORTED, status != W7Z_NO_MEMORY else { throw error(for: status) }
            try rejectPassword(certain: status == W7Z_WRONG_PASSWORD)
        }
    }

    /// - Parameter certain: false if the archive could be damaged instead.
    private func rejectPassword(certain: Bool) throws {
        if !certain, currentPassword == failedPassword { throw ExtractionError.wrongPasswordOrDamaged }
        failedPassword = currentPassword
        currentPassword = nil
        passwordText.wipe()
        passwordWasWrong = true
    }

    private func error(for status: Int32) -> ExtractionError {
        switch Int(status) {
        case W7Z_UNSUPPORTED:
            return .unsupportedFeature("It uses a compression or encryption method that Walnut can’t open yet.")
        case W7Z_NO_MEMORY:
            return .unsupportedFeature("It needs more memory to open than is available.")
        case W7Z_STOPPED: return .cancelled
        default: return .damaged
        }
    }

    // MARK: Called by 7-Zip

    fileprivate func currentPasswordPointer() -> UnsafePointer<CChar>? {
        if let pointer = passwordText.pointer { return pointer }
        guard failure == nil, let answer = password(passwordWasWrong) else {
            failure = failure ?? ExtractionError.cancelled
            return nil
        }
        currentPassword = answer
        return passwordText.store(answer)
    }

    fileprivate func begin(_ entry: w7z_entry) -> (stop: Bool, wantsData: Bool) {
        var wantsData = false
        let ok = attempt {
            wantsData = try sink.begin(Self.describe(entry))
            written = 0
        }
        return (!ok, wantsData)
    }

    private static func describe(_ entry: w7z_entry) -> ArchiveEntry {
        let kind: ArchiveEntry.Kind
        if entry.is_special != 0 {
            kind = .special
        } else if let target = entry.symlink {
            kind = .symlink(target: String(cString: target))
        } else if let target = entry.hardlink {
            kind = .hardlink(target: String(cString: target))
        } else {
            kind = entry.is_directory != 0 ? .directory : .file
        }
        return ArchiveEntry(
            index: Int(entry.index), path: String(cString: entry.path), kind: kind,
            declaredSize: entry.size >= 0 ? entry.size : nil,
            permissions: UInt16(truncatingIfNeeded: entry.mode),
            modified: entry.modified == .min ? nil : Date(timeIntervalSince1970: TimeInterval(entry.modified)),
            isEncrypted: entry.is_encrypted != 0)
    }

    private var written: Int64 = 0

    fileprivate func write(_ data: UnsafeRawPointer, _ count: Int) -> Bool {
        attempt {
            try sink.checkCancellation()
            try sink.write(UnsafeRawBufferPointer(start: data, count: count), at: written)
            written += Int64(count)
            sink.report(fractionRead: fractionRead)
        }
    }

    fileprivate func finish() -> Bool { attempt { try sink.finishEntry() } }
    fileprivate func shouldStop() -> Bool { !attempt { try sink.checkCancellation() } }

    /// Runs Swift code that may throw, and keeps the error for later.
    private func attempt(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            failure = failure ?? error
            return false
        }
    }

    private func makeCallbacks() -> w7z_callbacks {
        w7z_callbacks(
            context: Unmanaged.passUnretained(self).toOpaque(),
            read: { context, buffer, size in Int64(Session.from(context).read(into: buffer!, count: size)) },
            seek: { context, offset, whence in Session.from(context).seek(offset, whence) },
            password: { context in Session.from(context).currentPasswordPointer() },
            begin: { context, entry, wantsData in
                let answer = Session.from(context).begin(entry!.pointee)
                wantsData!.pointee = answer.wantsData ? 1 : 0
                return answer.stop ? 1 : 0
            },
            write: { context, data, size in Session.from(context).write(data!, size) ? 0 : 1 },
            finish: { context in Session.from(context).finish() ? 0 : 1 },
            should_stop: { context in Session.from(context).shouldStop() ? 1 : 0 })
    }

    private static func from(_ context: UnsafeMutableRawPointer?) -> Session {
        Unmanaged<Session>.fromOpaque(context!).takeUnretainedValue()
    }
}
