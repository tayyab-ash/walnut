import SwiftUI
import WalnutCore

/// What's inside an archive, with buttons to take it out.
struct BrowserView: View {
    @ObservedObject var browser: ArchiveBrowser

    var body: some View {
        VStack(spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if browser.catalog != nil || canOnlyExtract {
                Divider()
                bottomBar
            }
        }
        .frame(minWidth: 480, minHeight: 260)
        .sheet(isPresented: .constant(browser.question != nil)) {
            QuestionView(browser: browser).interactiveDismissDisabled()
        }
    }

    @ViewBuilder private var content: some View {
        switch browser.state {
        case .reading(let fraction):
            VStack(spacing: 10) {
                ProgressView(value: fraction).frame(width: 220).tint(.accentColor)
                Text("Reading the archive…").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .failed(let error):
            VStack(spacing: 6) {
                Image(systemName: error == .cancelled ? "lock" : "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(error == .cancelled ? Color.secondary : .orange)
                    .padding(.bottom, 4)
                    .accessibilityHidden(true)
                Text(error == .cancelled ? "The contents are hidden" : error.errorDescription ?? "").font(.headline)
                Text(error == .cancelled ? "This archive only shows its file names with the password." : error.failureReason ?? "")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if error == .cancelled || error == .wrongPasswordOrDamaged {
                    Button("Enter Password…") { Task { await browser.load() } }.padding(.top, 6)
                }
            }
            .frame(maxWidth: 340)
            .padding()
        case .ready(let catalog):
            if catalog.itemCount == 0 {
                Text("This archive is empty").foregroundStyle(.secondary)
            } else {
                ContentsList(browser: browser, catalog: catalog, matches: browser.matches)
                    .overlay {
                        if browser.matches?.isEmpty == true { Text("No matches").foregroundStyle(.secondary) }
                    }
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            status
            Spacer(minLength: 8)
            if browser.activity != nil {
                Button("Cancel") { browser.cancel() }
            } else {
                Button("Extract All") { extractAll() }
                    .help("Extract the whole archive into a new folder")
                Button("Extract Selected…") { Self.saveSelected(in: browser) }
                    .disabled(browser.selected.isEmpty)
                    .help("Save only the selected items, in a folder you choose")
            }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .frame(height: 42)
    }

    private var canOnlyExtract: Bool {
        if case .failed(.tooManyItems) = browser.state { return true }
        return false
    }

    @ViewBuilder private var status: some View {
        if let activity = browser.activity {
            ProgressView(value: activity.progress.fraction).frame(width: 90).tint(.accentColor)
            secondary(activity.title + "…")
        } else if let outcome = browser.outcome {
            Image(systemName: outcome.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(outcome.failed ? Color.orange : .green)
                .accessibilityHidden(true)
            secondary(outcome.text)
            if !outcome.items.isEmpty { Button("Show in Finder") { browser.showInFinder() }.buttonStyle(.link) }
        } else if let catalog = browser.catalog {
            secondary(summary(catalog))
        }
    }

    private func secondary(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).help(text)
    }

    private func summary(_ catalog: ArchiveCatalog) -> String {
        let chosen = browser.selected
        if chosen.isEmpty { return "\(ArchiveBrowser.items(catalog.itemCount)), \(Self.size(catalog.root.size)). Drag out what you need." }
        return "\(chosen.count.formatted()) selected, \(Self.size(chosen.reduce(0) { $0 &+ $1.size }))"
    }

    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

    private func extractAll() {
        JobQueue.shared.add([browser.archive])
        AppDelegate.shared?.showMainWindow()
    }

    @MainActor static func saveSelected(in browser: ArchiveBrowser) {
        let nodes = browser.selected
        guard !nodes.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = browser.archive.deletingLastPathComponent()
        panel.message = nodes.count == 1 ? "Choose where to save “\(nodes[0].name)”" : "Choose where to save \(ArchiveBrowser.items(nodes.count))"
        panel.prompt = "Extract"
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            Task { await browser.save(nodes, to: folder) }
        }
    }
}

/// Asks for a password, or whether to go on with something very large.
struct QuestionView: View {
    @ObservedObject var browser: ArchiveBrowser
    @State private var password = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch browser.question {
            case .password(let wrong):
                Text("“\(browser.name)” needs a password").font(.headline).lineLimit(1).truncationMode(.middle)
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onAppear { DispatchQueue.main.async { isFocused = true } }
                Text(wrong ? "That password didn’t work. Try again." : "Walnut remembers it until you close this window.")
                    .font(.callout)
                    .foregroundStyle(wrong ? Color.red : .secondary)
                buttons("Cancel", "OK") {
                    let entered = password
                    password = ""
                    browser.answer(.password(entered))
                }
            case .largeOutput(let output):
                Text("This is unusually large").font(.headline)
                Text("So far \(BrowserView.size(output.bytesSoFar)) came out of an archive of \(BrowserView.size(output.archiveBytes)), and you have \(BrowserView.size(output.availableBytes)) free. Only continue if you trust it.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                buttons("Stop", "Continue") { browser.answer(.proceed) }
            case nil:
                EmptyView()
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func buttons(_ no: String, _ yes: String, action: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button(no) { browser.cancel() }.keyboardShortcut(.cancelAction)
            Button(yes, action: action).keyboardShortcut(.defaultAction)
        }
    }
}
