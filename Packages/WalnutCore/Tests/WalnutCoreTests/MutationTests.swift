import XCTest
@testable import WalnutCore

/// Feeds scrambled archives to each decoder. They may fail in any way they
/// like, except by crashing, hanging, leaving files behind or writing outside.
final class MutationTests: ExtractionTestCase {
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {   // SplitMix64, so failures can be repeated
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func run(_ names: [String], with extractor: ArchiveExtractor, password: String) throws {
        extractors = [extractor]
        // Set WALNUT_MUTATIONS for a longer run.
        let rounds = ProcessInfo.processInfo.environment["WALNUT_MUTATIONS"].flatMap(Int.init) ?? 60
        var limits = ExtractionLimits()
        limits.askAboveBytes = 5_000_000
        for name in names {
            let original = try Data(contentsOf: fixture(name))
            for round in 0..<rounds {
                var random = Random(state: UInt64(round) &* 7919 &+ UInt64(original.count))
                var data = original
                for _ in 0..<Int.random(in: 1...6, using: &random) {
                    // Favour the start and end, where the headers are.
                    let near = Int.random(in: 0..<min(200, data.count), using: &random)
                    let index = [near, data.count - 1 - near, Int.random(in: 0..<data.count, using: &random)].randomElement(using: &random)!
                    data[index] = UInt8.random(in: 0...255, using: &random)
                }
                let url = sandbox.appendingPathComponent("m.bin")
                try data.write(to: url)
                let delegate = ScriptedDelegate(passwords: [password, password], allowLargeOutput: false)
                let result = try? extract(url, delegate: delegate, limits: limits)
                XCTAssertEqual(contents(of: out), result.map { [$0.folder.lastPathComponent] } ?? [], "\(name) round \(round)")
                XCTAssertEqual(contents(of: sandbox), ["m.bin", "out"], "\(name) round \(round) escaped")
                if let result { try FileManager.default.removeItem(at: result.folder) }

                // The same archive, browsed: list it and take every other item.
                let browser = ScriptedDelegate(passwords: [password, password, password], allowLargeOutput: false)
                guard let catalog = try? ListingTask(archive: url, delegate: browser).run() else { continue }
                let chosen = catalog.root.descendants.enumerated().filter { $0.offset % 2 == round % 2 }.map(\.element)
                let taken = try? ExtractionTask(archive: url, destination: out, delegate: browser, limits: limits).run(ArchiveSelection(chosen, from: catalog))
                XCTAssertEqual(contents(of: out), (taken?.items ?? []).compactMap { $0?.lastPathComponent.asFileName }.sorted(), "\(name) round \(round)")
                XCTAssertEqual(contents(of: sandbox), ["m.bin", "out"], "\(name) round \(round) escaped")
                for item in contents(of: out) { try FileManager.default.removeItem(at: out.appendingPathComponent(item)) }
            }
        }
    }

    func testSevenZip() throws {
        try run(["enc-names.7z", "enc-symlink.7z", "enc-two-passwords.7z", "la-7z-encrypted.7z"], with: SevenZipExtractor(), password: "walnut")
        try run(["la-rar4.rar", "la-rar4-unicode.rar", "la-rar4-solid-encrypted.rar", "la-rar5-solid.rar", "la-rar5-unicode.rar",
                 "la-rar5-solid-encrypted-names.rar", "stored.rar"], with: SevenZipExtractor(), password: "password")
    }

    func testLibarchive() throws {
        try run(["symlink-ok.zip", "aes256.zip", "basic.7z", "hardlink-ok.tar", "absolute.tar.gz", "la-rar4.rar", "la-rar5-solid.rar"],
                with: LibarchiveExtractor(), password: "walnut")
    }
}
