import Foundation

/// A hidden folder inside the destination, where results are prepared before
/// being moved into place. Being on the same volume makes that move a rename.
final class WorkFolder {
    static let prefix = ".walnut-extract-"
    private static let lockName = "lock"

    let url: URL
    private let destination: URL
    private let lockFD: Int32

    init(in destination: URL) throws {
        self.destination = destination
        url = destination.appendingPathComponent(Self.prefix + UUID().uuidString)
        Self.removeAbandoned(in: destination)
        guard mkdir(url.path, 0o700) == 0 else {
            throw ExtractionError.writing(destination.lastPathComponent, errno: errno)
        }
        // Held until we are done, so another Walnut won't tidy this folder away.
        lockFD = open(url.appendingPathComponent(Self.lockName).path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        if lockFD >= 0 { flock(lockFD, LOCK_EX | LOCK_NB) }
    }

    deinit { if lockFD >= 0 { close(lockFD) } }

    /// Moves a finished item out to the first name that is free. Never replaces anything.
    /// - Parameter name: gives the name for attempt 1, 2, 3…
    func move(_ item: URL, isDirectory: Bool, name: (Int) -> String) throws -> URL {
        for number in 1...10_000 {
            let target = destination.appendingPathComponent(name(number).asFileName)
            if renamex_np(item.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            var code = errno
            if code == ENOTSUP || code == EINVAL {
                // No exclusive rename on this volume. Claim the name with a new
                // empty item, which a plain rename may replace atomically.
                let claim = isDirectory ? mkdir(target.path, 0o700) : open(target.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
                if claim >= 0 {
                    if !isDirectory { close(claim) }
                    if rename(item.path, target.path) == 0 { return target }
                    code = errno
                    if isDirectory { rmdir(target.path) } else { unlink(target.path) }
                } else {
                    code = errno
                }
            }
            guard code == EEXIST || code == ENOTEMPTY else { throw ExtractionError.writing(name(1), errno: code) }
        }
        throw ExtractionError.writing(name(1), errno: EEXIST)
    }

    func discard() { Self.remove(url) }

    private static func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }

    /// Removes folders left behind if Walnut crashed or lost power. Only ones
    /// with our exact name and lock file, and whose lock nobody holds.
    static func removeAbandoned(in destination: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []
        for name in names where isWorkFolder(name) {
            let folder = destination.appendingPathComponent(name)
            let fd = open(folder.appendingPathComponent(lockName).path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { remove(folder) }
            close(fd)
        }
    }

    static func isWorkFolder(_ name: String) -> Bool {
        name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }
}
