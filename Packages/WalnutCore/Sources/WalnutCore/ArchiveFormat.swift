import Foundation

/// What a file looks like from its name and first bytes. Used to choose
/// between "damaged" and "unsupported", and to spot split archives.
public enum ArchiveFormat: String, CaseIterable, Sendable {
    case zip, sevenZip, rar, iso, tar, gzip

    public static let fileExtensions = ["zip", "7z", "rar", "iso", "tar", "tgz", "gz"]

    public static func fromContents(of url: URL) -> ArchiveFormat? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 512)).flatMap { $0 } ?? Data()
        func has(_ bytes: [UInt8], at offset: Int = 0) -> Bool {
            head.count >= offset + bytes.count && Array(head[offset..<offset + bytes.count]) == bytes
        }
        if has([0x50, 0x4B, 3, 4]) || has([0x50, 0x4B, 5, 6]) { return .zip }
        if has([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
        if has([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .rar }
        if has([0x1F, 0x8B]) { return .gzip }
        if has(Array("ustar".utf8), at: 257) { return .tar }
        if (try? handle.seek(toOffset: 32769)) != nil,
           (try? handle.read(upToCount: 5)) == Data("CD001".utf8) { return .iso }
        return nil
    }

    public static func fromName(_ name: String) -> ArchiveFormat? {
        switch (name as NSString).pathExtension.lowercased() {
        case "zip": return .zip
        case "7z": return .sevenZip
        case "rar": return .rar
        case "iso": return .iso
        case "tar": return .tar
        case "tgz": return .gzip
        case "gz": return name.lowercased().hasSuffix(".tar.gz") ? .gzip : nil
        default: return nil
        }
    }

    /// Whether a dropped file should be extracted rather than compressed. Goes
    /// by the name, because documents such as .docx are ZIP files inside.
    public static func looksLikeArchive(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        let name = url.lastPathComponent
        if fileExtensions.contains(url.pathExtension.lowercased()) || hasSplitName(name) { return true }
        return url.pathExtension.isEmpty && fromContents(of: url) != nil
    }

    private static func hasSplitName(_ name: String) -> Bool {
        [#"\.part\d+\.rar$"#, #"\.[rz]\d{2,3}$"#, #"\.(zip|7z|rar|tar|gz|tgz)\.\d{3}$"#]
            .contains { name.lowercased().range(of: $0, options: .regularExpression) != nil }
    }

    /// The folder name for an archive: its file name without archive extensions.
    public static func folderName(for archive: URL) -> String {
        var name = archive.lastPathComponent
        let lower = name.lowercased()
        for suffix in [".tar.gz", ".tgz", ".tar", ".zip", ".7z", ".rar", ".iso", ".gz"] where lower.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        name = name.trimmingCharacters(in: .whitespaces)
        // A leading dot would hide the folder; "." and ".." aren't names at all.
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? "Archive" : name
    }

    /// True if the file is one volume of a multi-part archive.
    static func isSplit(_ url: URL) -> Bool {
        if hasSplitName(url.lastPathComponent) { return true }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = [UInt8]((try? handle.read(upToCount: 64)).flatMap { $0 } ?? Data())
        if head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]) {       // RAR4
            return head.count > 11 && head[9] == 0x73 && head[10] & 1 != 0
        }
        if head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]) { // RAR5
            var index = 12
            func vint() -> UInt64? {
                var value: UInt64 = 0
                for shift in stride(from: UInt64(0), to: 63, by: 7) {
                    guard index < head.count else { return nil }
                    let byte = head[index]; index += 1
                    value |= UInt64(byte & 0x7F) << shift
                    if byte & 0x80 == 0 { return value }
                }
                return nil
            }
            guard vint() != nil, vint() == 1, let flags = vint() else { return false }
            if flags & 1 != 0 { _ = vint() }
            return (vint() ?? 0) & 1 != 0
        }
        if head.starts(with: [0x50, 0x4B]), let size = try? handle.seekToEnd(), size >= 22 { // ZIP
            let length = min(size, 22 + 65535)
            guard (try? handle.seek(toOffset: size - length)) != nil,
                  let tail = (try? handle.readToEnd()).flatMap({ $0 }),
                  let end = tail.range(of: Data([0x50, 0x4B, 5, 6]), options: .backwards),
                  tail.distance(from: end.lowerBound, to: tail.endIndex) >= 6 else { return false }
            let disk = UInt16(tail[end.lowerBound + 4]) | UInt16(tail[end.lowerBound + 5]) << 8
            return disk != 0 && disk != 0xFFFF
        }
        return false
    }

    /// Modern installer discs keep their files in a UDF volume and put only a
    /// "please use UDF" note in the ISO 9660 part that libarchive can read.
    static func hasUDFVolume(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: 32768)) != nil,
              let sectors = (try? handle.read(upToCount: 2048 * 32)).flatMap({ $0 }) else { return false }
        for start in stride(from: sectors.startIndex, to: sectors.endIndex, by: 2048) {
            let id = sectors[start...].dropFirst().prefix(5)
            if id == Data("NSR02".utf8) || id == Data("NSR03".utf8) { return true }
        }
        return false
    }
}
