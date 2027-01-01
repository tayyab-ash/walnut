import Foundation

/// Copies the "downloaded from the internet" mark from the archive to
/// everything extracted from it, so Gatekeeper still checks the contents.
///
/// A sandboxed app may not write the mark directly. It may copy it with
/// `fcopyfile`, in which case macOS keeps the download flag and event ID but
/// puts in our name and the current time.
final class Quarantine {
    private static let name = "com.apple.quarantine"
    private let value: [UInt8]
    private let archiveFD: Int32
    /// An empty file whose only attribute is the mark.
    private var templateFD: Int32 = -1

    /// Nil if the archive isn't quarantined.
    init?(copyingFrom descriptor: Int32) {
        guard let value = Self.read(descriptor) else { return nil }
        self.value = value
        archiveFD = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    }

    deinit {
        if archiveFD >= 0 { close(archiveFD) }
        if templateFD >= 0 { close(templateFD) }
    }

    /// Makes the template inside a private folder. Call before `apply`.
    func prepare(in folder: URL) {
        if templateFD >= 0 { close(templateFD) }
        templateFD = open(folder.appendingPathComponent("mark").path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard templateFD >= 0, !apply(directlyTo: templateFD) else { return }
        fcopyfile(archiveFD, templateFD, nil, copyfile_flags_t(COPYFILE_XATTR))
        // Drop everything else the archive carried, such as Finder tags.
        let size = flistxattr(templateFD, nil, 0, 0)
        guard size > 0 else { return }
        var names = [CChar](repeating: 0, count: size)
        let count = flistxattr(templateFD, &names, size, 0)
        for name in names.prefix(max(0, count)).split(separator: 0) {
            let name = String(decoding: name.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if name != Self.name { fremovexattr(templateFD, name, 0) }
        }
    }

    /// Returns false if the file could not be marked.
    func apply(to descriptor: Int32) -> Bool {
        if apply(directlyTo: descriptor) { return true }
        if templateFD >= 0 { fcopyfile(templateFD, descriptor, nil, copyfile_flags_t(COPYFILE_XATTR)) }
        return Self.read(descriptor) != nil
    }

    private func apply(directlyTo descriptor: Int32) -> Bool {
        fsetxattr(descriptor, Self.name, value, value.count, 0, 0) == 0
    }

    static func read(_ descriptor: Int32) -> [UInt8]? {
        let size = fgetxattr(descriptor, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        let count = fgetxattr(descriptor, name, &buffer, size, 0, 0)
        return count > 0 ? Array(buffer.prefix(count)) : nil
    }
}
