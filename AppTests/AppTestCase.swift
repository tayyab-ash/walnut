import XCTest
@testable import Walnut
import WalnutCore

/// These run inside the real, sandboxed app.
@MainActor
class AppTestCase: XCTestCase {
    var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A stored (uncompressed) ZIP with one file, built by hand.
    func makeZip(_ name: String, file: String = "a.txt", text: String = "hello") throws -> URL {
        let content = Data(text.utf8), path = Data(file.utf8)
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in content {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        crc = ~crc
        func le16(_ v: Int) -> Data { Data([UInt8(v & 255), UInt8(v >> 8 & 255)]) }
        func le32(_ v: Int) -> Data { le16(v & 0xFFFF) + le16(v >> 16 & 0xFFFF) }
        let common = le16(20) + le16(0x800) + le16(0) + le32(0x5A21_0000) + le32(Int(crc)) + le32(content.count) + le32(content.count) + le16(path.count) + le16(0)
        let local = Data([0x50, 0x4B, 3, 4]) + common + path + content
        let central = Data([0x50, 0x4B, 1, 2]) + le16(20) + common + le16(0) + le16(0) + le16(0) + le32(0) + le32(0) + path
        let end = Data([0x50, 0x4B, 5, 6]) + le32(0) + le16(1) + le16(1) + le32(central.count) + le32(local.count) + le16(0)
        let url = folder.appendingPathComponent(name)
        try (local + central + end).write(to: url)
        return url
    }

    func finish(_ queue: JobQueue) async throws {
        for _ in 0..<200 where queue.hasUnfinished { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertFalse(queue.hasUnfinished)
    }

    func quarantine(_ url: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: 512)
        let count = getxattr(url.path, "com.apple.quarantine", &buffer, buffer.count, 0, 0)
        return count > 0 ? String(decoding: buffer.prefix(count), as: UTF8.self) : nil
    }

    func lockedArchive() throws -> URL {
        let source = try XCTUnwrap(Bundle(for: AppTestCase.self).url(forResource: "locked", withExtension: "zip"))
        let copy = folder.appendingPathComponent("locked.zip")
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    func wait(until condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        var tries = 0
        while !condition(), tries < 200 {
            tries += 1
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let met = condition()
        XCTAssertTrue(met, "timed out", file: file, line: line)
    }
}
