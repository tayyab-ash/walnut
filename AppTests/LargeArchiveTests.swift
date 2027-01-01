import SwiftUI
import XCTest
@testable import Walnut
import WalnutCore

/// Runs only if there is a big archive to use. See "Testing" in the README.
@MainActor
final class LargeArchiveTests: AppTestCase {
    func testWindowStaysResponsive() async throws {
        let candidates = ["walnut-big.zip", "walnut-big.7z"].map { FileManager.default.temporaryDirectory.appendingPathComponent($0) }
        guard let archive = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("no big archive")
        }

        var settings = ExtractionSettings()
        settings.fixedFolder = folder
        let queue = JobQueue(settings: { settings })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 380), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView(queue: queue, selection: .constant(nil)))
        window.orderFrontRegardless()
        defer { window.close() }

        let memoryBefore = Self.footprint()
        var worstStall = 0.0, peakMemory = memoryBefore, updates = 0, lastFraction = 0.0
        let start = Date()
        queue.add([archive])
        // Ask the main thread to do something every 5 ms and see how late it is.
        while queue.hasUnfinished {
            let asked = DispatchTime.now().uptimeNanoseconds
            try await Task.sleep(nanoseconds: 5_000_000)
            if queue.jobs[0].status == .needsPassword(previousWasWrong: false) { queue.jobs[0].submit(password: "walnut") }
            worstStall = max(worstStall, Double(DispatchTime.now().uptimeNanoseconds - asked) / 1e6 - 5)
            peakMemory = max(peakMemory, Self.footprint())
            let fraction = queue.jobs[0].progress.fraction
            if fraction != lastFraction { updates += 1; lastFraction = fraction }
        }
        let seconds = -start.timeIntervalSinceNow
        guard case .finished(let result) = queue.jobs[0].status else { return XCTFail("\(queue.jobs[0].status)") }
        let gigabytes = Double(result.byteCount) / 1e9
        print(String(format: "LARGE %.1f GB in %.1f s (%.2f GB/s), worst main-thread delay %.0f ms, memory +%.0f MB, %d progress updates",
                     gigabytes, seconds, gigabytes / seconds, worstStall, Double(peakMemory - memoryBefore) / 1e6, updates))
        XCTAssertLessThan(worstStall, 250)
        XCTAssertLessThan(peakMemory - memoryBefore, 150_000_000)
        XCTAssertGreaterThan(updates, 5)
    }

    /// The memory figure Activity Monitor shows.
    private static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }
}
