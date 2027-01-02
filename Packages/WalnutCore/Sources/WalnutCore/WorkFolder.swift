import Foundation

/// A hidden folder inside the destination, where results are prepared before
/// being moved into place. Being on the same volume makes that move a rename.
final class WorkFolder {
    /// Thrown when a move would need copying.
    struct OtherVolume: Error {}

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
    /// - Parameter folder: where to, if not the destination.
    /// - Parameter name: gives the name for attempt 1, 2, 3…
    func move(_ item: URL, isDirectory: Bool, into folder: URL? = nil, name: (Int) -> String) throws -> URL {
        for number in 1...10_000 {
            let target = (folder ?? destination).appendingPathComponent(name(number).asFileName)
            if renamex_np(item.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            var code = errno
            if code == EXDEV { throw OtherVolume() }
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

    /// Moves a finished item out under its own name, and makes sure that it
    /// keeps the quarantine mark, which the sandbox takes off when renaming.
    func moveMarked(_ item: URL, into folder: URL? = nil, as newName: String? = nil, quarantine: Quarantine?) throws -> URL {
        var info = stat()
        guard lstat(item.path, &info) == 0 else { throw ExtractionError.writing(item.lastPathComponent, errno: errno) }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        let name = newName ?? item.lastPathComponent
        let fd = info.st_mode & S_IFMT == S_IFLNK ? -1 : open(item.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        defer { if fd >= 0 { close(fd) } }
        let target = try move(item, isDirectory: isDirectory, into: folder) { isDirectory ? numberedFolderName(name, $0) : numberedFileName(name, $0) }
        guard let quarantine, fd >= 0, !quarantine.apply(to: fd), !isDirectory else { return target }
        // A file by itself has nothing inside that is marked. Don't let it go.
        renamex_np(target.path, item.path, UInt32(RENAME_EXCL))
        throw ExtractionError.cannotWrite(name: name, reason: "It couldn’t be marked as downloaded, so macOS wouldn’t be able to check it.")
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
