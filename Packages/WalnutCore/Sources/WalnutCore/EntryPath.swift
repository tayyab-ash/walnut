import Foundation

/// A relative path from an archive that has been checked and split.
struct EntryPath: Hashable {
    /// Never empty strings, "." or "..".
    let components: [String]

    var name: String { components.last ?? "" }
    var parent: [String] { Array(components.dropLast()) }
    var string: String { components.joined(separator: "/") }

    /// Longer paths can't be opened by most apps, Finder included.
    private static let maxLength = 1000

    init(_ raw: String) throws {
        guard !Self.isAbsolute(raw) else { throw ExtractionError.unsafePath(raw) }
        var parts: [String] = []
        for part in raw.utf8.split(separator: UInt8(ascii: "/")) {
            let part = String(decoding: part, as: UTF8.self)
            if part == "." { continue }
            // Even "a/../b" is refused: no honest archiver writes it.
            if part == ".." { throw ExtractionError.unsafePath(raw) }
            guard part.utf8.count <= 255 * 3, !part.utf8.contains(0) else {
                throw ExtractionError.writing(part, errno: ENAMETOOLONG)
            }
            parts.append(part.asFileName)
        }
        guard raw.utf8.count <= Self.maxLength else {
            throw ExtractionError.writing(parts.last ?? raw, errno: ENAMETOOLONG)
        }
        components = parts
    }

    static func isAbsolute(_ path: String) -> Bool {
        let bytes = Array(path.utf8.prefix(3))
        guard let first = bytes.first else { return false }
        if first == UInt8(ascii: "/") || first == UInt8(ascii: "\\") { return true }
        // Windows drive: "C:\" or "C:/"
        return bytes.count == 3
            && (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(first & 0xDF)
            && bytes[1] == UInt8(ascii: ":")
            && (bytes[2] == UInt8(ascii: "/") || bytes[2] == UInt8(ascii: "\\"))
    }
}

extension String {
    /// Spelled the way macOS spells file names, with accents as separate
    /// characters. APFS doesn't mind either way, but on exFAT a file created
    /// with a composed "Ü" shows up in listings and then can't be opened.
    var asFileName: String {
        let text = self as CFString
        var buffer = [CChar](repeating: 0, count: CFStringGetMaximumSizeOfFileSystemRepresentation(text))
        return CFStringGetFileSystemRepresentation(text, &buffer, buffer.count) ? String(cString: buffer) : self
    }
}

/// Like `numberedName`, but "App.app" becomes "App 2.app", or it would stop being an app.
func numberedFolderName(_ name: String, _ number: Int) -> String {
    let suffix = (name as NSString).pathExtension
    guard ["app", "bundle", "framework", "plugin", "pkg"].contains(suffix.lowercased()) else { return numberedName(name, number) }
    return numberedName((name as NSString).deletingPathExtension, number) + "." + suffix
}

/// "photo.jpg" becomes "photo 2.jpg".
func numberedFileName(_ name: String, _ number: Int) -> String {
    let suffix = (name as NSString).pathExtension
    return numberedName((name as NSString).deletingPathExtension, number) + (suffix.isEmpty ? "" : "." + suffix)
}

/// "Name", then "Name 2", "Name 3"…
func numberedName(_ base: String, _ number: Int) -> String {
    number < 2 ? base : "\(base) \(number)"
}
