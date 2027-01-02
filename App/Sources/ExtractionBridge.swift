import WalnutCore
import Foundation

/// Something only the user can decide.
enum ExtractionQuestion: Equatable {
    case password(previousWasWrong: Bool)
    case largeOutput(LargeOutput)
}

enum ExtractionAnswer {
    case password(String)
    case proceed
    case stop
}

/// Carries calls from the extraction thread to the main thread. Questions make
/// that thread wait until the user replies.
final class ExtractionBridge: ExtractionDelegate, @unchecked Sendable {
    private let update: @MainActor (ExtractionProgress) -> Void
    private let ask: @MainActor (ExtractionQuestion, @escaping (ExtractionAnswer) -> Void) -> Void

    init(
        update: @escaping @MainActor (ExtractionProgress) -> Void,
        ask: @escaping @MainActor (ExtractionQuestion, @escaping (ExtractionAnswer) -> Void) -> Void
    ) {
        self.update = update
        self.ask = ask
    }

    func extractionDidProgress(_ progress: ExtractionProgress) {
        DispatchQueue.main.async { [self] in MainActor.assumeIsolatedCompat { update(progress) } }
    }

    func extractionNeedsPassword(previousWasWrong: Bool) -> String? {
        guard case .password(let text) = wait(for: .password(previousWasWrong: previousWasWrong)) else { return nil }
        return text
    }

    func extractionShouldContinue(_ output: LargeOutput) -> Bool {
        if case .proceed = wait(for: .largeOutput(output)) { return true }
        return false
    }

    private func wait(for question: ExtractionQuestion) -> ExtractionAnswer {
        let answered = DispatchSemaphore(value: 0)
        var result = ExtractionAnswer.stop
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolatedCompat { ask(question) { result = $0; answered.signal() } }
        }
        answered.wait()
        return result
    }
}
