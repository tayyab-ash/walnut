import Foundation

/// A hidden folder inside the destination where an archive is unpacked before
/// being moved into place. Being on the same volume makes that move a rename.
///
/// Everything is created relative to an open folder descriptor, never through
/// a symlink, and never over an existing item:
/// - each parent folder is opened one component at a time with `O_NOFOLLOW`
/// - files are created with `O_EXCL`
/// - symlinks are held back until every file is written, then checked
final class StagingArea: EntrySink {
    private let work: WorkFolder
    private let destination: URL
    private var contents: URL { work.url.appendingPathComponent("contents") }
    private let rootFD: Int32

    private let quarantine: Quarantine?
    private let outputGuard: OutputGuard
    private let isCancelled: () -> Bool
    private let onProgress: (_ fraction: Double, _ path: String, _ bytes: Int64) -> Void

    private struct OpenFile {
        let fd: Int32
        let path: EntryPath
        let entry: ArchiveEntry
        var end: Int64 = 0
    }
    private var openFile: OpenFile?
    private var openParent: (path: [String], fd: Int32)?
    private var folders: [(path: [String], permissions: UInt16, modified: Date?)] = []
    private var symlinks: [(path: EntryPath, target: String)] = []
    private var symlinkTargets: [EntryPath: String] = [:]
    /// Entries that were saved under another name because theirs was taken.
    private var renamed: [EntryPath: EntryPath] = [:]
    private var noHardlinks = false
    /// True if each item was chosen by the user and goes out by itself. They
    /// are then kept apart in numbered folders: "0/Photos", "1/Photos".
    private let keepsItemsApart: Bool
    /// Special files, and links that would have led out of their item.
    private(set) var leftOutCount = 0
    private var currentPath = ""
    private var fraction = 0.0

    private(set) var fileCount = 0
    var byteCount: Int64 { outputGuard.bytes }
    var renamedCount: Int { renamed.count }

    init(
        in destination: URL,
        quarantine: Quarantine?,
        outputGuard: OutputGuard,
        keepsItemsApart: Bool = false,
        isCancelled: @escaping () -> Bool,
        onProgress: @escaping (Double, String, Int64) -> Void
    ) throws {
        self.destination = destination
        self.quarantine = quarantine
        self.outputGuard = outputGuard
        self.keepsItemsApart = keepsItemsApart
        self.isCancelled = isCancelled
        self.onProgress = onProgress
        work = try WorkFolder(in: destination)
        let contents = work.url.appendingPathComponent("contents")
        rootFD = mkdir(contents.path, 0o700) == 0
            ? open(contents.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) : -1
        guard rootFD >= 0 else {
            let code = errno
            work.discard()
            throw ExtractionError.writing(destination.lastPathComponent, errno: code)
        }
        quarantine?.prepare(in: work.url)
        do { try mark(rootFD, name: destination.lastPathComponent) } catch {
            work.discard()
            throw error
        }
    }

    deinit {
        closeAll()
        if rootFD >= 0 { close(rootFD) }
    }

    // MARK: Receiving entries

    func checkCancellation() throws {
        if isCancelled() { throw ExtractionError.cancelled }
    }

    func report(fractionRead: Double) {
        fraction = max(fraction, min(1, fractionRead))
        onProgress(fraction, currentPath, outputGuard.bytes)
    }

    func begin(_ entry: ArchiveEntry) throws -> Bool {
        try checkCancellation()
        let path = try EntryPath(entry.path)
        currentPath = keepsItemsApart ? path.components.dropFirst().joined(separator: "/") : path.string
        try outputGuard.addItem()

        switch entry.kind {
        case .special:
            leftOutCount += 1
            return false
        case .directory:
            _ = try openFolder(path.components)
            folders.append((path.components, entry.permissions, entry.modified))
            return false
        case .symlink(let target):
            guard !path.components.isEmpty else { throw ExtractionError.unsafePath(entry.path) }
            symlinks.append((path, target.asFileName))
            symlinkTargets[path] = target.asFileName
            return false
        case .hardlink(let target):
            try link(path, to: try EntryPath(target))
            return false
        case .file:
            guard !path.components.isEmpty else { throw ExtractionError.damaged }
            if let size = entry.declaredSize, size > 0 { try outputGuard.requireSpace(for: size) }
            let parent = try openFolder(path.parent)
            let (fd, name) = try createUnique(path) { name in
                openat(parent, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            openFile = OpenFile(fd: fd, path: EntryPath(parent: path.parent, name: name), entry: entry)
            try mark(fd, name: name)
            return true
        }
    }

    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws {
        guard let file = openFile, offset >= 0 else { throw ExtractionError.damaged }
        let (end, overflow) = offset.addingReportingOverflow(Int64(bytes.count))
        guard !overflow else { throw ExtractionError.damaged }
        // Counts holes too: a sparse file looks its full size to the user.
        if end > file.end {
            try outputGuard.addBytes(end - file.end)
            openFile?.end = end
        }
        var done = 0
        while done < bytes.count {
            let count = pwrite(file.fd, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
            if count < 0 {
                if errno == EINTR { continue }
                throw ExtractionError.writing(file.path.name, errno: errno)
            }
            done += count
        }
    }

    func finishEntry() throws {
        guard let file = openFile else { return }
        openFile = nil
        defer { close(file.fd) }
        // A sparse file can end in a hole.
        if let size = file.entry.declaredSize, size > file.end {
            try outputGuard.addBytes(size - file.end)
            guard ftruncate(file.fd, off_t(size)) == 0 else {
                throw ExtractionError.writing(file.path.name, errno: errno)
            }
        }
        fchmod(file.fd, Self.safePermissions(file.entry.permissions, minimum: 0o600, fallback: 0o644))
        Self.setModified(file.entry.modified, of: file.fd)
        fileCount += 1
    }

    func discardEntry() throws {
        guard let file = openFile else { return }
        openFile = nil
        close(file.fd)
        let parent = try openFolder(file.path.parent)
        guard unlinkat(parent, file.path.name, 0) == 0 else {
            throw ExtractionError.writing(file.path.name, errno: errno)
        }
        renamed[try EntryPath(file.entry.path)] = nil
        outputGuard.removeItem(bytes: file.end)
    }

    // MARK: Finishing

    /// Creates the links, applies folder attributes and moves the result to
    /// "name", or "name 2" and so on. Returns where it ended up.
    /// - Parameter skipsSingleFolder: if the archive holds one folder and
    ///   nothing else, move that folder itself instead of wrapping it.
    func moveIntoPlace(named name: String, skipsSingleFolder: Bool = false) throws -> URL {
        try finishContents()
        if skipsSingleFolder, let inner = singleFolder() {
            let target = try work.move(contents.appendingPathComponent(inner), isDirectory: true) { numberedFolderName(inner, $0) }
            discard()
            return target
        }
        let target = try work.move(contents, isDirectory: true) { numberedName(name, $0) }
        // In the sandbox, the rename takes the mark off the folder itself.
        // Everything inside is already marked, so this isn't worth failing for.
        _ = quarantine?.apply(to: rootFD)
        discard()
        return target
    }

    /// For items kept apart: moves each one out under its own name, or "name 2".
    /// Returns where they ended up, by number. Ones that were left out are missing.
    func moveItemsIntoPlace(named names: [String]) throws -> [Int: URL] {
        try finishContents()
        var moved: [(number: Int, from: URL, to: URL)] = []
        do {
            for (number, name) in names.enumerated() {
                let item = contents.appendingPathComponent(String(number)).appendingPathComponent(name.asFileName)
                var info = stat()
                guard lstat(item.path, &info) == 0 else { continue }
                moved.append((number, item, try work.moveMarked(item, quarantine: quarantine)))
            }
        } catch {
            // All or nothing. They have only just arrived, so they're still ours.
            for item in moved { renamex_np(item.to.path, item.from.path, UInt32(RENAME_EXCL)) }
            throw error
        }
        discard()
        return Dictionary(uniqueKeysWithValues: moved.map { ($0.number, $0.to) })
    }

    private func finishContents() throws {
        try createSymlinks()
        // Deepest first: changing a folder's contents changes its date.
        for item in folders.sorted(by: { $0.path.count > $1.path.count }) where !item.path.isEmpty {
            let fd = try openFolder(item.path)
            fchmod(fd, Self.safePermissions(item.permissions, minimum: 0o700, fallback: 0o755))
            Self.setModified(item.modified, of: fd)
        }
        fchmod(rootFD, 0o755)
        closeAll()
        try checkCancellation()
    }

    private func singleFolder() -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: contents.path), names.count == 1,
              let name = names.first, !name.hasPrefix(".") else { return nil }
        var info = stat()
        guard fstatat(rootFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        // Without the wrapper, a link up to the top level would lead into the
        // user's own folder. Keep the wrapper then.
        for link in symlinks {
            let inside = LinkCheck.staysInside(parent: Array(link.path.parent.dropFirst()), target: link.target) { path in
                symlinkTargets.first { $0.key.components.dropFirst().joined(separator: "/") == path }?.value
            }
            if !inside { return nil }
        }
        return name
    }

    /// Deletes the temporary folder and everything still in it.
    func discard() {
        closeAll()
        work.discard()
    }

    private func closeAll() {
        if let file = openFile { close(file.fd) }
        openFile = nil
        if let parent = openParent { close(parent.fd) }
        openParent = nil
    }

    // MARK: Folders

    /// Opens a folder inside the staging area, creating what's missing. The
    /// descriptor stays valid until the next call.
    private func openFolder(_ path: [String], create: Bool = true) throws -> Int32 {
        if path.isEmpty { return rootFD }
        if let openParent, openParent.path == path { return openParent.fd }

        var current = rootFD
        do {
            for name in path {
                var isNew = false
                if create {
                    if mkdirat(current, name, 0o700) == 0 {
                        isNew = true
                    } else if errno != EEXIST {
                        throw ExtractionError.writing(name, errno: errno)
                    }
                }
                let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                // An earlier file has this name: the archive contradicts itself.
                guard next >= 0 else {
                    throw errno == ENOTDIR || errno == ELOOP || errno == ENOENT
                        ? ExtractionError.damaged : ExtractionError.writing(name, errno: errno)
                }
                if current != rootFD { close(current) }
                current = next
                if isNew {
                    fchmod(current, 0o755)
                    try mark(current, name: name)
                }
            }
        } catch {
            if current != rootFD { close(current) }
            throw error
        }
        if let openParent { close(openParent.fd) }
        openParent = (path, current)
        return current
    }

    /// Runs `create` with the entry's name, then "name 2"… until it's free.
    /// Archives can hold two items whose names differ only by case, or even
    /// not at all, and both should survive.
    private func createUnique(_ path: EntryPath, _ create: (String) -> Int32) throws -> (Int32, String) {
        for number in 1...10_000 {
            let name = number == 1 ? path.name : numberedFileName(path.name, number)
            let result = create(name)
            if result >= 0 {
                if number > 1 { renamed[path] = EntryPath(parent: path.parent, name: name) }
                return (result, name)
            }
            guard errno == EEXIST else { throw ExtractionError.writing(path.name, errno: errno) }
        }
        throw ExtractionError.writing(path.name, errno: EEXIST)
    }

    // MARK: Links

    private func link(_ path: EntryPath, to target: EntryPath) throws {
        guard !path.components.isEmpty, !target.components.isEmpty else { throw ExtractionError.unsafePath(path.string) }
        if path == target { return }
        if let held = symlinkTargets[target] {
            symlinks.append((path, held))
            symlinkTargets[path] = held
            return
        }
        let source = renamed[target] ?? target
        // openFolder only remembers one folder, so keep our own copy of this one.
        let sourceFolder = dup(try openFolder(source.parent, create: false))
        guard sourceFolder >= 0 else { throw ExtractionError.writing(path.name, errno: errno) }
        defer { close(sourceFolder) }
        var info = stat()
        guard fstatat(sourceFolder, source.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG else { throw ExtractionError.damaged }

        let parent = try openFolder(path.parent)
        do {
            _ = try createUnique(path) { name in
                let result = linkat(sourceFolder, source.name, parent, name, 0)
                if result != 0, errno == ENOTSUP || errno == EOPNOTSUPP { noHardlinks = true }
                return result
            }
        } catch {
            // Disks such as exFAT can't share one file between two names.
            guard noHardlinks else { throw error }
            try copy(source.name, in: sourceFolder, size: Int64(info.st_size), to: path, parent: parent)
        }
        fileCount += 1
    }

    private func copy(_ name: String, in folder: Int32, size: Int64, to path: EntryPath, parent: Int32) throws {
        // A copy takes real space, so it counts like any other output.
        try outputGuard.requireSpace(for: size)
        let input = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw ExtractionError.writing(path.name, errno: errno) }
        defer { close(input) }
        let (output, _) = try createUnique(path) {
            openat(parent, $0, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        defer { close(output) }
        try mark(output, name: path.name)
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            try checkCancellation()
            let count = read(input, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0 else { throw ExtractionError.writing(path.name, errno: errno) }
            try outputGuard.addBytes(Int64(count))
            var done = 0
            while done < count {
                let written = buffer.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + done, count - done) }
                guard written > 0 else { throw ExtractionError.writing(path.name, errno: errno) }
                done += written
            }
        }
        var info = stat()
        if fstat(input, &info) == 0 {
            fchmod(output, info.st_mode & 0o777)
            Self.setModified(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)), of: output)
        }
    }

    private func createSymlinks() throws {
        var created: [(path: EntryPath, target: String, name: String)] = []
        for item in symlinks {
            guard !item.target.isEmpty else { throw ExtractionError.damaged }
            if keepsItemsApart, EntryPath.isAbsolute(item.target) {
                leftOutCount += 1
                continue
            }
            guard !EntryPath.isAbsolute(item.target) else {
                throw ExtractionError.unsafePath("\(item.path.string) → \(item.target)")
            }
            let parent = try openFolder(item.path.parent)
            var info = stat()
            if fstatat(parent, item.path.name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR {
                // Other entries were stored "through" this link: a known attack.
                throw ExtractionError.unsafePath(item.path.string)
            }
            let (_, name) = try createUnique(item.path) { symlinkat(item.target, parent, $0) }
            created.append((item.path, item.target, name))
        }
        // Check once all links exist, because links can go through other links.
        var leadAway: [(path: EntryPath, target: String, name: String)] = []
        for item in created where !linkStaysInside(parent: item.path.parent, target: item.target) {
            guard keepsItemsApart else { throw ExtractionError.unsafePath("\(item.path.string) → \(item.target)") }
            leadAway.append(item)
        }
        for item in leadAway {
            let parent = try openFolder(item.path.parent)
            guard unlinkat(parent, item.name, 0) == 0 else { throw ExtractionError.writing(item.name, errno: errno) }
            leftOutCount += 1
        }
    }

    private func linkStaysInside(parent: [String], target: String) -> Bool {
        // An item that goes out by itself ("0/Photos") must not reach for what
        // is around it, because there that's the user's own folder.
        let root = keepsItemsApart ? Array(parent.prefix(2)) : []
        if keepsItemsApart, root.count < 2 { return false }
        return LinkCheck.staysInside(parent: Array(parent.dropFirst(root.count)), target: target) { inner in
            let path = (root + [inner]).joined(separator: "/")
            var info = stat()
            guard fstatat(rootFD, path, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFLNK else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            return readlinkat(rootFD, path, &buffer, Int(PATH_MAX)) > 0 ? String(cString: buffer) : "/"
        }
    }

    // MARK: Attributes

    private func mark(_ fd: Int32, name: String) throws {
        guard let quarantine, !quarantine.apply(to: fd) else { return }
        throw ExtractionError.cannotWrite(name: name, reason: "It couldn’t be marked as downloaded, so macOS wouldn’t be able to check it.")
    }

    /// Drops setuid, setgid, sticky, and write access for other users.
    private static func safePermissions(_ raw: UInt16, minimum: UInt16, fallback: UInt16) -> mode_t {
        raw & 0o777 == 0 ? fallback : raw & 0o755 | minimum
    }

    private static func setModified(_ date: Date?, of fd: Int32) {
        guard let seconds = date?.timeIntervalSince1970, seconds > 0, seconds < 253_402_300_800 else { return }
        let time = timespec(tv_sec: Int(seconds), tv_nsec: 0)
        var times = (time, time)
        withUnsafePointer(to: &times) { pointer in
            pointer.withMemoryRebound(to: timespec.self, capacity: 2) { _ = futimens(fd, $0) }
        }
    }
}

private extension EntryPath {
    init(parent: [String], name: String) { components = parent + [name] }
}
