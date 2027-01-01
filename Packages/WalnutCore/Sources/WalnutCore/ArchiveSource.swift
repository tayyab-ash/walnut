import Foundation

/// Reads the archive file for a decoder written in C, and remembers errors
/// that C code can't pass along.
class ArchiveSource {
    let size: Int64
    private(set) var position: Int64 = 0
    /// The first error raised inside a callback.
    var failure: Error?

    private let fd: Int32
    let sink: EntrySink

    init(_ url: URL, sink: EntrySink) throws {
        self.sink = sink
        fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            size = 0
            throw ExtractionError.opening(url, errno: errno)
        }
        var info = stat()
        fstat(fd, &info)
        size = Int64(info.st_size)
    }

    deinit { if fd >= 0 { close(fd) } }

    var fractionRead: Double { size > 0 ? Double(min(position, size)) / Double(size) : 0 }

    /// Returns -1 on failure or cancel, and 0 at the end.
    func read(into buffer: UnsafeMutableRawPointer, count wanted: Int) -> Int {
        do { try sink.checkCancellation() } catch {
            failure = failure ?? error
            return -1
        }
        var count: Int
        repeat { count = pread(fd, buffer, wanted, off_t(position)) } while count < 0 && errno == EINTR
        if count < 0 {
            failure = failure ?? ExtractionError.cannotRead(reason: String(cString: strerror(errno)) + ".")
            return -1
        }
        position += Int64(count)
        return count
    }

    func seek(_ offset: Int64, _ whence: Int32) -> Int64 {
        let base: Int64
        switch whence {
        case SEEK_SET: base = 0
        case SEEK_CUR: base = position
        case SEEK_END: base = size
        default: return -1
        }
        let (target, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, target >= 0 else { return -1 }
        position = target
        return target
    }
}

/// A C string for a password. Overwritten before its memory is released.
final class SecretText {
    private var copy: UnsafeMutablePointer<CChar>?

    var pointer: UnsafePointer<CChar>? { copy.map { UnsafePointer($0) } }

    @discardableResult
    func store(_ text: String) -> UnsafePointer<CChar>? {
        wipe()
        copy = strdup(text)
        return pointer
    }

    func wipe() {
        guard let copy else { return }
        memset_s(copy, strlen(copy), 0, strlen(copy))
        free(copy)
        self.copy = nil
    }

    deinit { wipe() }
}
