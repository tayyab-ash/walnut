import CArchive
import Foundation

/// Writes ZIP and TAR.GZ using the bundled libarchive.
struct LibarchiveBuilder: ArchiveBuilder {
    func build(_ session: BuildSession, options: ArchiveOptions) throws {
        // libarchive converts file names using the thread's locale.
        let utf8 = newlocale(LC_CTYPE_MASK, "UTF-8", nil)
        let previous = uselocale(utf8)
        defer {
            uselocale(previous)
            freelocale(utf8)
        }
        guard let archive = archive_write_new() else { throw ExtractionError.cannotCreate(reason: "Out of memory.") }
        defer { archive_write_free(archive) }

        func check(_ result: Int32) throws {
            if let failure = session.failure { throw failure }
            guard result == ARCHIVE_OK || result == ARCHIVE_WARN else {
                let message = archive_error_string(archive).map { String(cString: $0) } ?? "Unknown error"
                throw ExtractionError.cannotCreate(reason: message + ".")
            }
        }

        let level: String
        switch options.compression {
        case .fast: level = "1"
        case .normal: level = "6"
        case .smallest: level = "9"
        }
        switch options.format {
        case .zip:
            try check(archive_write_set_format_zip(archive))
            try check(archive_write_set_format_option(archive, "zip", "hdrcharset", "UTF-8"))
            try check(archive_write_set_format_option(archive, "zip", "compression-level", level))
            if let password = options.password {
                // Anything but a clear OK must stop here, or the archive
                // would silently come out unencrypted.
                guard archive_write_set_format_option(archive, "zip", "encryption", "aes256") == ARCHIVE_OK,
                      archive_write_set_passphrase(archive, password) == ARCHIVE_OK else {
                    throw ExtractionError.cannotCreate(reason: "The password couldn’t be set.")
                }
            }
        case .tarGzip:
            guard options.password == nil else { throw ExtractionError.cannotCreate(reason: "TAR.GZ archives can’t have a password.") }
            try check(archive_write_set_format_pax_restricted(archive))
            try check(archive_write_add_filter_gzip(archive))
            try check(archive_write_set_filter_option(archive, "gzip", "compression-level", level))
        case .sevenZip:
            throw ExtractionError.unsupportedFormat
        }
        archive_write_set_bytes_per_block(archive, 256 << 10)
        archive_write_set_bytes_in_last_block(archive, 1)   // no padding

        let context = Unmanaged.passUnretained(session).toOpaque()
        try check(archive_write_open2(archive, context, nil, { _, context, data, count in
            let session = Unmanaged<BuildSession>.fromOpaque(context!).takeUnretainedValue()
            return session.attempt { try session.write(data!, count: count) } ? count : -1
        }, nil, nil))

        let size = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { buffer.deallocate() }
        for (index, item) in session.tree.items.enumerated() {
            try session.checkCancellation()
            guard let entry = archive_entry_new() else { throw ExtractionError.cannotCreate(reason: "Out of memory.") }
            defer { archive_entry_free(entry) }
            archive_entry_set_pathname_utf8(entry, item.path)
            archive_entry_set_mtime(entry, time_t(item.modified), 0)
            archive_entry_set_perm(entry, item.mode & 0o777)
            // No owner: it means nothing on another computer and would give away the user's name.
            switch item.kind {
            case .directory:
                archive_entry_set_filetype(entry, UInt32(S_IFDIR))
                try check(archive_write_header(archive, entry))
            case .symlink(let target):
                archive_entry_set_filetype(entry, UInt32(S_IFLNK))
                archive_entry_set_symlink_utf8(entry, target)
                try check(archive_write_header(archive, entry))
            case .file:
                archive_entry_set_filetype(entry, UInt32(S_IFREG))
                archive_entry_set_size(entry, item.size)
                let fd = try session.openFile(index)
                defer { session.closeFile(fd) }
                try check(archive_write_header(archive, entry))
                while true {
                    let count = try session.read(fd, into: buffer, count: size)
                    if count == 0 { break }
                    let written = archive_write_data(archive, buffer, count)
                    if written != count { try check(Int32(ARCHIVE_FATAL)) }
                }
            }
            try check(archive_write_finish_entry(archive))
        }
        try check(archive_write_close(archive))
    }
}
