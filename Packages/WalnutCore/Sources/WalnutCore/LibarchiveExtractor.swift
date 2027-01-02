import CArchive
import Foundation

/// Decodes ZIP, 7z, RAR, ISO, TAR and TAR.GZ using the bundled libarchive.
public struct LibarchiveExtractor: ArchiveExtractor {
    public init() {}

    public static var version: String { String(cString: archive_version_details()) }

    /// libarchive inspects the contents itself, so it is always worth trying.
    public func canExtract(_ archive: URL) -> Bool { true }

    /// For a list, the sink declines every entry, which skips its data.
    public func list(_ url: URL, into sink: EntrySink, password: (Bool) -> String?) throws {
        try extract(url, only: nil, into: sink, password: password)
    }

    public func extract(_ url: URL, only wanted: Set<Int>?, into sink: EntrySink, password: (Bool) -> String?) throws {
        // libarchive converts file names using the thread's locale, which in
        // an app is plain ASCII unless we say otherwise.
        let utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", nil)
        let previous = uselocale(utf8)
        defer {
            uselocale(previous)
            freelocale(utf8)
        }
        try withoutActuallyEscaping(password) { password in
            let source = try Source(url, sink: sink, password: password)
            try withExtendedLifetime(source) { try Reader(url, source: source, sink: sink).run() }
        }
    }
}

/// State shared with libarchive's callbacks.
private final class Source: ArchiveSource {
    private static let largestChunk = 1 << 20
    private static let smallestChunk = 1 << 15
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: largestChunk, alignment: 4096)
    /// Grows while reading straight on, and starts small after each jump, when
    /// often only an entry's header is wanted.
    private var chunk = smallestChunk
    private var lastEnd: Int64 = -1
    private let password: (Bool) -> String?
    private let passwordText = SecretText()
    private var askedForEntry = false

    init(_ url: URL, sink: EntrySink, password: @escaping (Bool) -> String?) throws {
        self.password = password
        try super.init(url, sink: sink)
    }

    deinit { buffer.deallocate() }

    func read(_ out: UnsafeMutablePointer<UnsafeRawPointer?>?) -> Int {
        out?.pointee = UnsafeRawPointer(buffer)
        chunk = position == lastEnd ? min(chunk * 2, Self.largestChunk) : Self.smallestChunk
        let count = read(into: buffer, count: chunk)
        lastEnd = position
        return count
    }

    func beginEntry() { askedForEntry = false }

    /// libarchive calls this again, for the same entry, if a password is wrong.
    func nextPassword() -> UnsafePointer<CChar>? {
        passwordText.wipe()
        guard failure == nil, let answer = password(askedForEntry) else {
            failure = failure ?? ExtractionError.cancelled
            return nil
        }
        askedForEntry = true
        return passwordText.store(answer)
    }
}

private struct Reader {
    let url: URL
    let source: Source
    let sink: EntrySink
    let archive: OpaquePointer

    init(_ url: URL, source: Source, sink: EntrySink) throws {
        guard let archive = archive_read_new() else { throw ExtractionError.cannotRead(reason: "Out of memory.") }
        self.url = url
        self.source = source
        self.sink = sink
        self.archive = archive

        // Only what Walnut supports: every extra format is extra attack surface.
        archive_read_support_filter_gzip(archive)
        archive_read_support_format_zip_seekable(archive)
        archive_read_support_format_7zip(archive)
        archive_read_support_format_rar(archive)
        archive_read_support_format_rar5(archive)
        archive_read_support_format_iso9660(archive)
        archive_read_support_format_tar(archive)
        // Keep reading after the end marker, so the gzip checksum is verified.
        archive_read_set_format_option(archive, "tar", "read_concatenated_archives", "1")

        let context = Unmanaged.passUnretained(source).toOpaque()
        archive_read_set_passphrase_callback(archive, context) { _, context in
            Unmanaged<Source>.fromOpaque(context!).takeUnretainedValue().nextPassword()
        }
        archive_read_set_callback_data(archive, context)
        archive_read_set_read_callback(archive) { _, context, out in
            Unmanaged<Source>.fromOpaque(context!).takeUnretainedValue().read(out)
        }
        archive_read_set_seek_callback(archive) { _, context, offset, whence in
            Unmanaged<Source>.fromOpaque(context!).takeUnretainedValue().seek(offset, whence)
        }
        archive_read_set_skip_callback(archive) { _, context, count in
            let source = Unmanaged<Source>.fromOpaque(context!).takeUnretainedValue()
            let start = source.position
            // Never skip past the end, or a truncated archive would look complete.
            let step = min(count, max(0, source.size - start))
            return source.seek(step, SEEK_CUR) - start
        }
    }

    func run() throws {
        defer { archive_read_free(archive) }
        guard archive_read_open1(archive) == ARCHIVE_OK else { throw failure(beforeFirstEntry: true) }

        var count = 0
        var bytes: Int64 = 0
        while !sink.hasEverything {
            try sink.checkCancellation()
            source.beginEntry()
            var entry: OpaquePointer?
            let result = archive_read_next_header(archive, &entry)
            if result == ARCHIVE_EOF { break }
            guard result == ARCHIVE_OK || result == ARCHIVE_WARN, let entry else {
                throw failure(beforeFirstEntry: count == 0)
            }
            count += 1
            let encrypted = archive_entry_is_encrypted(entry) != 0
            if encrypted, let name = undecryptableFormat { throw ExtractionError.encryptionUnsupported(format: name) }

            if var item = try describe(entry) {
                item.index = count - 1
                item.isEncrypted = encrypted
                if try sink.begin(item) {
                    bytes += try copyData(encrypted: encrypted)
                    try sink.finishEntry()
                } else if item.kind == .file {
                    bytes += item.declaredSize ?? 0
                }
            }
            sink.report(fractionRead: source.fractionRead)
        }

        if format == ARCHIVE_FORMAT_ISO9660, !sink.hasEverything, ArchiveFormat.hasUDFVolume(url), bytes < source.size / 4 {
            throw ExtractionError.unsupportedFeature(
                "This disc image keeps its files in the UDF format, which Walnut can’t read. Double-click it in Finder to open it as a disk instead.")
        }
    }

    private var format: Int32 { archive_format(archive) & ARCHIVE_FORMAT_BASE_MASK }

    private var undecryptableFormat: String? {
        switch format {
        case ARCHIVE_FORMAT_7ZIP: return "7z"
        case ARCHIVE_FORMAT_RAR, ARCHIVE_FORMAT_RAR_V5: return "RAR"
        default: return nil
        }
    }

    private func copyData(encrypted: Bool) throws -> Int64 {
        var end: Int64 = 0
        while true {
            try sink.checkCancellation()
            var block: UnsafeRawPointer?
            var size = 0
            var offset: la_int64_t = 0
            let result = archive_read_data_block(archive, &block, &size, &offset)
            if result == ARCHIVE_EOF { return end }
            guard result == ARCHIVE_OK else {
                let error = failure(beforeFirstEntry: false)
                // ZIP's password check is only 8 or 16 bits long, so a wrong
                // password can pass it and show up here as bad data.
                throw encrypted && error as? ExtractionError == .damaged ? ExtractionError.wrongPasswordOrDamaged : error
            }
            if size > 0, let block {
                try sink.write(UnsafeRawBufferPointer(start: block, count: size), at: offset)
                end = max(end, offset + Int64(size))
            }
            sink.report(fractionRead: source.fractionRead)
        }
    }

    // MARK: Entry details

    /// Nil for entries that Walnut leaves out on purpose.
    private func describe(_ entry: OpaquePointer) throws -> ArchiveEntry? {
        guard let path = string(archive_entry_pathname_utf8(entry), archive_entry_pathname(entry)) else {
            throw ExtractionError.damaged
        }
        // Resource forks that macOS stores beside the real files in a ZIP.
        if format == ARCHIVE_FORMAT_ZIP, path.hasPrefix("__MACOSX/") { return nil }

        let kind: ArchiveEntry.Kind
        if let target = string(archive_entry_hardlink_utf8(entry), archive_entry_hardlink(entry)) {
            kind = .hardlink(target: target)
        } else {
            switch archive_entry_filetype(entry) {
            case S_IFDIR: kind = .directory
            case S_IFLNK:
                kind = .symlink(target: string(archive_entry_symlink_utf8(entry), archive_entry_symlink(entry)) ?? "")
            case S_IFREG, 0: kind = path.hasSuffix("/") ? .directory : .file
            default: kind = .special
            }
        }
        return ArchiveEntry(
            path: path, kind: kind,
            declaredSize: archive_entry_size_is_set(entry) != 0 ? archive_entry_size(entry) : nil,
            permissions: UInt16(archive_entry_perm(entry) & 0o7777),
            modified: archive_entry_mtime_is_set(entry) != 0
                ? Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(entry))) : nil)
    }

    /// Prefers libarchive's UTF-8 version. Old ZIPs don't record which
    /// encoding they used; CP437 is what the ZIP format specifies for them.
    private func string(_ utf8: UnsafePointer<CChar>?, _ raw: UnsafePointer<CChar>?) -> String? {
        if let utf8, let text = String(validatingUTF8: utf8) { return text }
        guard let raw else { return nil }
        if let text = String(validatingUTF8: raw) { return text }
        let data = Data(bytes: raw, count: strlen(raw))
        let encoding = format == ARCHIVE_FORMAT_ZIP
            ? String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
            : .isoLatin1
        return String(data: data, encoding: encoding) ?? String(data: data, encoding: .isoLatin1)
    }

    // MARK: Errors

    private func failure(beforeFirstEntry: Bool) -> Error {
        if let error = source.failure { return error }
        let message = archive_error_string(archive).map { String(cString: $0).lowercased() } ?? ""

        if message.contains("encrypt") || message.contains("crypto codec") {
            if let name = undecryptableFormat { return ExtractionError.encryptionUnsupported(format: name) }
            if message.contains("unsupported") { return ExtractionError.unsupportedFeature("It uses a kind of ZIP encryption that Walnut can’t decrypt.") }
        }
        if message.contains("passphrase") { return ExtractionError.wrongPassword }
        if message.contains("solid archive support unavailable") {
            return ExtractionError.unsupportedFeature("It’s a “solid” RAR4 archive, which Walnut can’t open yet.")
        }
        if message.contains("dictionary size is not supported") {
            return ExtractionError.unsupportedFeature("It was compressed with a dictionary larger than 64 MB, which Walnut can’t open yet.")
        }
        if message.contains("unsupported") || message.contains("not supported") || message.contains("unavailable") {
            return ExtractionError.unsupportedFeature("It uses a compression method that Walnut can’t open yet.")
        }
        if beforeFirstEntry, message.contains("unrecognized archive format") {
            // Nothing readable: judge by what the file claims to be.
            switch ArchiveFormat.fromContents(of: url) ?? ArchiveFormat.fromName(url.lastPathComponent) {
            case nil: return ExtractionError.unsupportedFormat
            case .gzip where ArchiveFormat.fromName(url.lastPathComponent) != .gzip:
                return ExtractionError.unsupportedFeature("It’s a single compressed file, not a TAR.GZ archive.")
            default: return ExtractionError.damaged
            }
        }
        return ExtractionError.damaged
    }
}
