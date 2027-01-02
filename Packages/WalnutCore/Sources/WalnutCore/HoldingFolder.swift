import Foundation

/// A hidden folder for items that have left the archive but don't have their
/// final place yet: files being dragged out, and previews.
public final class HoldingFolder: @unchecked Sendable {
    private let work: WorkFolder
    private let lock = NSLock()
    private var quarantine: Quarantine?

    /// Extract into this folder.
    public var url: URL { work.url }

    public init(in folder: URL) throws { work = try WorkFolder(in: folder) }

    deinit { work.discard() }

    /// Right beside where an item is going, so that it only has to be renamed.
    /// The sandbox may allow just the item itself. Then it's made in `fallback`.
    public convenience init(beside target: URL, otherwise fallback: URL) throws {
        do { try self.init(in: target.deletingLastPathComponent()) } catch { try self.init(in: fallback) }
    }

    /// Gives an item its final place. If that name is taken, uses "name 2"
    /// instead. Returns where it ended up.
    public func move(_ item: URL, to target: URL) throws -> URL {
        let mark = lock.withLock { () -> Quarantine? in
            if quarantine == nil { quarantine = Self.quarantine(of: item, template: work.url) }
            return quarantine
        }
        let folder = target.deletingLastPathComponent(), name = target.lastPathComponent
        do {
            return try work.moveMarked(item, into: folder, as: name, quarantine: mark)
        } catch is WorkFolder.OtherVolume {
            return try copy(item, into: folder, as: name)
        }
    }

    private func copy(_ item: URL, into folder: URL, as name: String) throws -> URL {
        var info = stat()
        guard lstat(item.path, &info) == 0 else { throw ExtractionError.writing(name, errno: errno) }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        for number in 1...10_000 {
            let target = folder.appendingPathComponent((isDirectory ? numberedFolderName(name, number) : numberedFileName(name, number)).asFileName)
            // Claims the name first, so a failed copy only ever removes its own.
            if isDirectory {
                if mkdir(target.path, 0o700) != 0 {
                    if errno == EEXIST { continue }
                    throw ExtractionError.writing(name, errno: errno)
                }
            } else {
                let claim = open(target.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
                if claim < 0 {
                    if errno == EEXIST { continue }
                    throw ExtractionError.writing(name, errno: errno)
                }
                close(claim)
            }
            let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW) | (isDirectory ? copyfile_flags_t(COPYFILE_RECURSIVE) : 0)
            // With a slash, the contents go into the folder that's there already.
            guard copyfile(item.path + (isDirectory ? "/" : ""), target.path, nil, flags) == 0 else {
                let code = errno
                try? FileManager.default.removeItem(at: target)
                throw ExtractionError.writing(name, errno: code)
            }
            try? FileManager.default.removeItem(at: item)
            return target
        }
        throw ExtractionError.writing(name, errno: EEXIST)
    }

    private static func quarantine(of item: URL, template folder: URL) -> Quarantine? {
        let fd = open(item.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let mark = Quarantine(copyingFrom: fd)
        mark?.prepare(in: folder)
        return mark
    }

    /// Deletes everything that is still in it.
    public func discard() { work.discard() }

    /// Deletes what a crash left behind.
    public static func removeAbandoned(in folder: URL) { WorkFolder.removeAbandoned(in: folder) }
}
