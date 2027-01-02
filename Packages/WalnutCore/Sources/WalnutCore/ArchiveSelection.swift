import Foundation

/// Items to take out of an archive, each to be saved by itself: "docs/a.txt"
/// becomes "a.txt", and "docs" stays a folder with everything in it.
public struct ArchiveSelection: Sendable {
    let catalog: ArchiveCatalog
    /// The chosen items, in order.
    public let nodes: [ArchiveNode]
    /// The path for each entry, starting with the number of its item.
    let paths: [Int: String]
    /// What a hard link has to point to now.
    let hardlinkTargets: [Int: String]
    /// Entries whose contents already went to a hard link's name.
    let alreadySaved: Set<Int>

    /// The entries that have to be read.
    var indices: Set<Int> { Set(paths.keys).subtracting(alreadySaved) }

    /// - Parameter chosen: from this catalog. Ones inside another chosen folder
    ///   come along with that, and aren't saved a second time.
    public init(_ chosen: [ArchiveNode], from catalog: ArchiveCatalog) {
        self.catalog = catalog
        let nodes = Self.outermost(chosen)
        self.nodes = nodes
        var paths: [Int: String] = [:]
        for (number, node) in nodes.enumerated() {
            let skipped = node.path.count - 1
            for item in [node] + node.descendants {
                for index in item.indices where paths[index] == nil {
                    paths[index] = ([String(number)] + item.path.dropFirst(skipped)).joined(separator: "/")
                }
            }
        }

        // A hard link shares its contents with an earlier entry. If that one
        // wasn't chosen, save it under the name of the first link to it.
        var targets: [Int: String] = [:]
        var saved: Set<Int> = []
        for index in paths.keys.sorted() {
            guard let source = catalog.hardlinkSources[index], let path = paths[index] else { continue }
            if let target = paths[source] {
                targets[index] = target
            } else {
                paths[source] = path
                saved.insert(index)
            }
        }
        self.paths = paths
        hardlinkTargets = targets
        alreadySaved = saved
    }

    /// Drops nodes that are inside another one of them.
    private static func outermost(_ nodes: [ArchiveNode]) -> [ArchiveNode] {
        let folders = Set(nodes.filter { $0.kind == .folder }.map(\.path))
        return nodes.filter { node in !node.path.indices.dropFirst().contains { folders.contains(Array(node.path[..<$0])) } }
    }
}

/// Passes on only the chosen entries, under their new paths.
final class SelectionSink: EntrySink {
    private let selection: ArchiveSelection
    private let staging: StagingArea
    private var waitingFor: Set<Int>
    private var current: Int?

    init(_ selection: ArchiveSelection, into staging: StagingArea) {
        self.selection = selection
        self.staging = staging
        waitingFor = selection.indices
    }

    var hasEverything: Bool { waitingFor.isEmpty }

    func checkCancellation() throws { try staging.checkCancellation() }

    func begin(_ entry: ArchiveEntry) throws -> Bool {
        try checkCancellation()
        guard waitingFor.contains(entry.index), let path = selection.paths[entry.index] else { return false }
        var entry = entry
        entry.path = path
        if case .hardlink = entry.kind {
            guard let target = selection.hardlinkTargets[entry.index] else { throw ExtractionError.damaged }
            entry.kind = .hardlink(target: target)
        }
        current = entry.index
        if try staging.begin(entry) { return true }
        waitingFor.remove(entry.index)
        return false
    }

    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64) throws { try staging.write(bytes, at: offset) }

    func finishEntry() throws {
        try staging.finishEntry()
        if let current { waitingFor.remove(current) }
    }

    func discardEntry() throws { try staging.discardEntry() }
    func report(fractionRead: Double) { staging.report(fractionRead: fractionRead) }
}
