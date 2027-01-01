import Foundation

public struct ExtractionLimits: Sendable {
    /// Ask the user once the output is larger than this…
    public var askAboveBytes: Int64 = 2 << 30
    /// …and also more than this many times the size of the archive.
    public var askAboveRatio: Int64 = 20
    /// Ask the user above this many items.
    public var askAboveItems = 500_000
    /// Always leave this much free on the disk.
    public var reservedBytes: Int64 = 256 << 20
    /// Free bytes on the volume holding the folder. Replaceable for tests.
    public var availableBytes: @Sendable (_ folder: URL) -> Int64 = { ExtractionLimits.availableBytes(at: $0) }

    public init() {}

    public static func availableBytes(at folder: URL) -> Int64 {
        var info = statfs()
        let free = statfs(folder.path, &info) == 0 ? Int64(clamping: UInt64(info.f_bavail) * UInt64(info.f_bsize)) : 0
        // Includes space macOS can free on demand, such as purgeable caches.
        let values = try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return max(free, values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

/// What the user is asked about when an archive expands unusually far.
public struct LargeOutput: Sendable, Equatable {
    public let bytesSoFar: Int64
    public let itemsSoFar: Int
    public let archiveBytes: Int64
    public let availableBytes: Int64
}

/// Counts real output, so a lying header can't get past it.
final class OutputGuard {
    private let limits: ExtractionLimits
    private let archiveBytes: Int64
    private let folder: URL
    private let confirm: (LargeOutput) -> Bool

    private(set) var bytes: Int64 = 0
    private(set) var items = 0
    private var askBytes: Int64
    private var askItems: Int
    /// Asking macOS for the free space takes milliseconds, which adds up over
    /// thousands of small files. So remember the answer, and count down from it.
    private var measuredSpace: Int64 = .min
    private var bytesWhenMeasured: Int64 = 0
    private static let measureAgainAfter: Int64 = 64 << 20

    init(limits: ExtractionLimits, archiveBytes: Int64, folder: URL, confirm: @escaping (LargeOutput) -> Bool) {
        self.limits = limits
        self.archiveBytes = archiveBytes
        self.folder = folder
        self.confirm = confirm
        askBytes = max(limits.askAboveBytes, archiveBytes.saturatingMultiply(by: limits.askAboveRatio))
        askItems = limits.askAboveItems
    }

    func addItem() throws {
        items += 1
        if items > askItems {
            try ask()
            askItems = askItems.saturatingMultiply(by: 10)
        }
    }

    /// Call before writing `count` more bytes.
    func addBytes(_ count: Int64) throws {
        let (total, overflow) = bytes.addingReportingOverflow(count)
        guard !overflow else { throw ExtractionError.diskFull }
        bytes = total
        try requireSpace(for: count)
        if bytes > askBytes {
            try ask()
            askBytes = max(askBytes, bytes).saturatingMultiply(by: 10)
        }
    }

    /// Takes back an item that was deleted again.
    func removeItem(bytes count: Int64) {
        items -= 1
        bytes -= count
    }

    /// Fails early, before writing anything, if `count` bytes can't fit.
    func requireSpace(for count: Int64) throws {
        let used = bytes - bytesWhenMeasured
        if used <= Self.measureAgainAfter, measuredSpace > .min, count <= measuredSpace - used - limits.reservedBytes { return }
        measuredSpace = limits.availableBytes(folder)
        bytesWhenMeasured = bytes
        guard count <= measuredSpace - limits.reservedBytes else { throw ExtractionError.diskFull }
    }

    private func ask() throws {
        let question = LargeOutput(
            bytesSoFar: bytes, itemsSoFar: items, archiveBytes: archiveBytes,
            availableBytes: limits.availableBytes(folder))
        guard confirm(question) else { throw ExtractionError.cancelled }
    }
}

private extension FixedWidthInteger {
    /// For non-negative values.
    func saturatingMultiply(by other: Self) -> Self {
        let (value, overflow) = multipliedReportingOverflow(by: other)
        return overflow ? .max : value
    }
}
