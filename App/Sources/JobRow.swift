import SwiftUI
import UniformTypeIdentifiers
import WalnutCore

struct JobRow: View {
    @ObservedObject var job: ArchiveJob
    var remove: () -> Void

    @State private var password = ""
    @FocusState private var passwordFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(job.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help((job.resultItem ?? job.archive).path)
                    Spacer(minLength: 8)
                    trailingButtons
                }
                detail
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(job.name)
    }

    private var icon: NSImage {
        // A new archive doesn't exist yet, so go by its type.
        job.isCreating
            ? NSWorkspace.shared.icon(for: UTType(filenameExtension: job.archive.pathExtension) ?? .archive)
            : NSWorkspace.shared.icon(forFile: job.archive.path)
    }

    // MARK: Buttons

    @ViewBuilder private var trailingButtons: some View {
        switch job.status {
        case .finished, .created:
            Button("Show in Finder") { job.showInFinder() }
                .controlSize(.small)
            removeButton
        case .failed, .cancelled:
            removeButton
        case .cancelling:
            EmptyView()
        case .waiting, .needsAccess, .working:
            Button("Cancel") { job.cancel() }
                .controlSize(.small)
                .accessibilityLabel("Cancel \(job.name)")
        case .needsPassword, .needsConfirmation:
            EmptyView()   // These have their own Cancel next to the question.
        }
    }

    private var removeButton: some View {
        Button(action: remove) { Image(systemName: "xmark") }
            .buttonStyle(.borderless)
            .help("Remove from list")
            .accessibilityLabel("Remove \(job.name) from list")
    }

    // MARK: Status

    @ViewBuilder private var detail: some View {
        switch job.status {
        case .waiting: secondary("Waiting")
        case .needsAccess: secondary("Waiting for folder access")
        case .cancelling: secondary("Cancelling…")
        case .cancelled: secondary("Cancelled")
        case .working: working
        case .needsPassword(let wrong): passwordPrompt(previousWasWrong: wrong)
        case .needsConfirmation(let output): largeOutputPrompt(output)
        case .created(let result):
            secondary("\(files(result.fileCount)), \(size(result.sourceBytes)) packed into \(size(result.archiveBytes))",
                      symbol: "checkmark.circle.fill", color: .green)
            if result.archive.lastPathComponent != job.name { secondary("Saved as “\(result.archive.lastPathComponent)”") }
            if let note = job.note { secondary(note) }
        case .finished(let result):
            secondary("\(files(result.fileCount)), \(size(result.byteCount)) in “\(result.folder.lastPathComponent)”",
                      symbol: "checkmark.circle.fill", color: .green)
            if let note = job.note { secondary(note) }
        case .failed(let error):
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(error.errorDescription ?? "")
                    Text(error.failureReason ?? "").foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
            .accessibilityElement(children: .combine)
        }
    }

    private func secondary(_ text: String, symbol: String? = nil, color: Color = .secondary) -> some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true) }
            Text(text).foregroundStyle(.secondary).lineLimit(2)
        }
        .font(.callout)
    }

    private var working: some View {
        VStack(alignment: .leading, spacing: 3) {
            ProgressView(value: job.progress.fraction)
                .tint(.accentColor)
                .accessibilityLabel("Progress")
            HStack {
                Text(job.progress.currentFile.isEmpty ? "Starting…" : job.progress.currentFile)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(size(job.progress.bytesWritten)).monospacedDigit()
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private func passwordPrompt(previousWasWrong: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(previousWasWrong ? "That password didn’t work. Try again." : "This archive needs a password.")
                .foregroundStyle(previousWasWrong ? Color.red : Color.secondary)
            HStack {
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($passwordFocused)
                    .onSubmit(submit)
                    .onExitCommand { job.cancel() }
                Button("Extract", action: submit)
                    .buttonStyle(.borderedProminent)
                Button("Cancel") { job.cancel() }
            }
        }
        .font(.callout)
        .onAppear { DispatchQueue.main.async { passwordFocused = true } }
        .onDisappear { password = "" }
    }

    private func submit() {
        let entered = password
        password = ""
        job.submit(password: entered)
    }

    private func largeOutputPrompt(_ output: LargeOutput) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("This archive is unusually large. So far \(size(output.bytesSoFar)) in \(items(output.itemsSoFar)) came out of \(size(output.archiveBytes)), and you have \(size(output.availableBytes)) free. Only continue if you trust it.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Stop") { job.cancel() }
                    .buttonStyle(.borderedProminent)
                Button("Continue") { job.continueLargeOutput() }
            }
        }
        .font(.callout)
    }

    private func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count.formatted()) files" }

    private func items(_ count: Int) -> String { count == 1 ? "1 item" : "\(count.formatted()) items" }

    private func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }
}
