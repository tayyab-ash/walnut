import Foundation
import SevenZip

/// Writes 7z using the bundled 7-Zip.
struct SevenZipBuilder: ArchiveBuilder {
    func build(_ session: BuildSession, options: ArchiveOptions) throws {
        guard options.format == .sevenZip else { throw ExtractionError.unsupportedFormat }
        let context = Context(session)
        var writer = w7z_writer(
            context: Unmanaged.passUnretained(context).toOpaque(),
            describe: { context, index, item in Context.from(context).describe(Int(index), item!) },
            open_item: { context, index in
                let session = Context.from(context).session
                var fd: Int32 = -1
                return session.attempt { fd = try session.openFile(Int(index)) } ? Int64(fd) : -1
            },
            read_item: { context, handle, buffer, size in
                let session = Context.from(context).session
                var count = 0
                return session.attempt { count = try session.read(Int32(handle), into: buffer!, count: size) } ? Int64(count) : -1
            },
            close_item: { context, handle in Context.from(context).session.closeFile(Int32(handle)) },
            write: { context, data, size in
                let session = Context.from(context).session
                return session.attempt { try session.write(data!, count: size) } ? Int64(size) : -1
            },
            seek: { context, offset, whence in
                let session = Context.from(context).session
                var position: Int64 = 0
                return session.attempt { position = try session.seek(offset, whence) } ? position : -1
            },
            set_size: { context, size in
                let session = Context.from(context).session
                return session.attempt { try session.setSize(size) } ? 0 : 1
            },
            should_stop: { context in
                let session = Context.from(context).session
                return session.attempt { try session.checkCancellation() } ? 0 : 1
            })

        let password = SecretText()
        if let text = options.password { password.store(text) }
        let threads = Int32(min(ProcessInfo.processInfo.activeProcessorCount, 8))
        // Peaks at about half of this: 1 GB at most, and 400 MB on a small Mac.
        let memory = UInt32(min(max(ProcessInfo.processInfo.physicalMemory / (8 << 20), 1024), 2048))
        let level: Int32
        switch options.compression {
        case .fast: level = 1
        case .normal: level = 5
        case .smallest: level = 7
        }
        let status = withExtendedLifetime(context) {
            w7z_create(&writer, UInt32(session.tree.items.count), password.pointer, options.hidesNames ? 1 : 0, level, threads, memory)
        }
        if let failure = session.failure { throw failure }
        switch Int(status) {
        case W7Z_OK: return
        case W7Z_NO_MEMORY: throw ExtractionError.cannotCreate(reason: "There isn’t enough memory.")
        default: throw ExtractionError.cannotCreate(reason: "7-Zip reported an error.")
        }
    }

    private final class Context {
        let session: BuildSession
        private var path: UnsafeMutablePointer<CChar>?
        private var target: UnsafeMutablePointer<CChar>?

        init(_ session: BuildSession) { self.session = session }
        deinit {
            free(path)
            free(target)
        }

        static func from(_ context: UnsafeMutableRawPointer?) -> Context {
            Unmanaged<Context>.fromOpaque(context!).takeUnretainedValue()
        }

        /// The strings stay valid until the next call, which is all the library needs.
        func describe(_ index: Int, _ out: UnsafeMutablePointer<w7z_item>) -> Int32 {
            guard session.attempt({ try session.checkCancellation() }) else { return 1 }
            let item = session.tree.items[index]
            free(path)
            free(target)
            path = strdup(item.path)
            target = nil
            if case .symlink(let text) = item.kind { target = strdup(text) }
            out.pointee = w7z_item(
                path: path, symlink: target, size: item.size, modified: item.modified,
                mode: UInt32(item.mode & (S_IFMT | 0o777)), is_directory: item.kind == .directory ? 1 : 0)
            return 0
        }
    }
}
