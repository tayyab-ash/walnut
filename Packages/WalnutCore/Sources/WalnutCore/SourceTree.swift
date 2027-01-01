import Foundation

/// Everything that goes into a new archive, listed before any writing starts.
struct SourceTree {
    struct Item {
        enum Kind: Equatable { case file, directory, symlink(target: String) }
        let location: String
        /// Path inside the archive.
        let path: String
        let kind: Kind
        let size: Int64
        let mode: mode_t
        let modified: Int64
    }

    private(set) var items: [Item] = []
    private(set) var totalBytes: Int64 = 0
    /// Links that lead outside the archive, pipes, sockets and devices.
    private(set) var leftOut = 0

    init(_ roots: [URL], checkCancellation: () throws -> Void) throws {
        var usedNames = Set<String>()
        for root in roots {
            // Two files from different folders can have the same name.
            let original = root.lastPathComponent.precomposedStringWithCanonicalMapping
            let stem = (original as NSString).deletingPathExtension, suffix = (original as NSString).pathExtension
            var name = original, number = 1
            while !usedNames.insert(name.lowercased()).inserted {
                number += 1
                name = numberedName(stem, number) + (suffix.isEmpty ? "" : "." + suffix)
            }
            try add(root.path, as: name, checkCancellation: checkCancellation)
        }
        removeLinksThatLeadOutside()
    }

    private mutating func add(_ location: String, as path: String, checkCancellation: () throws -> Void) throws {
        var pending = [(location, path)]
        while let (listed, path) = pending.popLast() {
            var location = listed
            try checkCancellation()
            let name = (path as NSString).lastPathComponent
            var info = stat()
            if lstat(location, &info) != 0, errno == ENOENT {
                // exFAT lists names in one spelling but may only find the other.
                location = location.precomposedStringWithCanonicalMapping
            }
            guard lstat(location, &info) == 0 else { throw ExtractionError.adding(name, errno: errno) }
            func append(_ kind: Item.Kind, size: Int64 = 0) {
                items.append(Item(location: location, path: path, kind: kind, size: size,
                                  mode: info.st_mode, modified: Int64(info.st_mtimespec.tv_sec)))
            }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                append(.file, size: Int64(info.st_size))
                totalBytes += Int64(info.st_size)
            case S_IFDIR:
                append(.directory)
                guard let handle = opendir(location) else { throw ExtractionError.adding(name, errno: errno) }
                defer { closedir(handle) }
                var names: [String] = []
                while let entry = readdir(handle) {
                    let child = withUnsafePointer(to: &entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
                    }
                    if child == "." || child == ".." || child == ".DS_Store" || WorkFolder.isWorkFolder(child) { continue }
                    names.append(child)
                }
                // Reversed, because the last one added is the next one handled.
                for child in names.sorted().reversed() {
                    pending.append((location + "/" + child, path + "/" + child.precomposedStringWithCanonicalMapping))
                }
            case S_IFLNK:
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                guard readlink(location, &buffer, Int(PATH_MAX)) > 0 else { throw ExtractionError.adding(name, errno: errno) }
                append(.symlink(target: String(cString: buffer)))
            default:
                leftOut += 1
            }
        }
    }

    /// Walnut refuses archives with such links, and so do other careful apps,
    /// so an archive containing one couldn't be opened again.
    private mutating func removeLinksThatLeadOutside() {
        while true {
            var targets: [String: String] = [:]
            for case let item in items { if case .symlink(let target) = item.kind { targets[item.path] = target } }
            if targets.isEmpty { return }
            let before = items.count
            items.removeAll { item in
                guard case .symlink(let target) = item.kind else { return false }
                let parent = item.path.split(separator: "/").dropLast().map(String.init)
                return !LinkCheck.staysInside(parent: parent, target: target) { targets[$0] }
            }
            leftOut += before - items.count
            if items.count == before { return }
        }
    }
}
