import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var queue: JobQueue
    @Binding var selection: ArchiveJob.ID?
    @State private var isTargeted = false

    var body: some View {
        Group {
            if queue.jobs.isEmpty {
                DropZone(
                    isTargeted: isTargeted,
                    open: { OpenPanel.chooseArchives(for: queue) },
                    browse: { OpenPanel.browseArchives() },
                    create: { OpenPanel.chooseFiles(for: queue) })
            } else {
                VStack(spacing: 0) {
                    jobList
                    Divider()
                    bottomBar
                }
                .overlay {
                    if isTargeted {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                            .padding(4)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .frame(minWidth: 400, minHeight: 300)
        .onDrop(of: [.fileURL], isTargeted: $isTargeted, perform: drop)
        .sheet(item: $queue.draft, onDismiss: queue.draftClosed) { draft in
            NewArchiveView(draft: draft) { queue.create($0) }
        }
    }

    private var jobList: some View {
        ScrollViewReader { scroller in
            List(selection: $selection) {
                ForEach(queue.jobs) { job in
                    JobRow(job: job) { queue.remove(job) }
                }
            }
            .listStyle(.inset)
            .accessibilityLabel("Archives")
            .onDeleteCommand {
                if let job = queue.jobs.first(where: { $0.id == selection }) { queue.remove(job) }
            }
            // A question is no use below the edge of the window.
            .onChange(of: queue.jobs.first(where: \.needsAnswer)?.id) { id in
                guard let id else { return }
                withAnimation { scroller.scrollTo(id, anchor: .center) }
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            Button("Open…") { OpenPanel.chooseArchives(for: queue) }
                .help("Extract archives")
            Button("New Archive…") { OpenPanel.chooseFiles(for: queue) }
                .help("Compress files and folders")
            Spacer()
            Button("Clear") { queue.clearFinished() }
                .disabled(!queue.hasFinished)
                .help("Remove finished items from this list")
                .accessibilityLabel("Clear finished")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        let files = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        // Wait for all of them: what happens depends on the whole set.
        let group = DispatchGroup()
        let lock = NSLock()
        var found: [(Int, URL)] = []
        for (index, provider) in files.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { lock.withLock { found.append((index, url)) } }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let urls = lock.withLock { found.sorted { $0.0 < $1.0 }.map(\.1) }
            MainActor.assumeIsolatedCompat {
                queue.userTookOver()
                queue.open(urls)
            }
        }
        return !files.isEmpty
    }
}

struct DropZone: View {
    var isTargeted: Bool
    var open: () -> Void
    var browse: () -> Void
    var create: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image("WalnutMark")
                .resizable()
                .scaledToFit()
                .frame(width: 92, height: 92)
                .scaleEffect(isTargeted ? 1.08 : 1)
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(isTargeted ? "Let go to start" : "Drop files here")
                    .font(.title2.weight(.semibold))
                Text("Archives are extracted. Anything else is compressed.")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            HStack {
                Button("Open…", action: open)
                    .keyboardShortcut(.defaultAction)
                    .help("Extract ZIP, 7z, RAR, ISO, TAR and TAR.GZ archives")
                    .accessibilityHint("Choose archives to extract")
                Button("Browse…", action: browse)
                    .help("Look inside an archive, and take out only what you need")
                    .accessibilityHint("Choose an archive to look inside")
                Button("New Archive…", action: create)
                    .help("Compress files and folders")
                    .accessibilityHint("Choose files and folders to compress")
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.accentColor.opacity(isTargeted ? 0.12 : 0.04))
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    Color.accentColor.opacity(isTargeted ? 1 : 0.45),
                    style: StrokeStyle(lineWidth: isTargeted ? 2.5 : 1.5, dash: isTargeted ? [] : [7, 5]))
        }
        .padding(18)
        .animation(.easeOut(duration: 0.15), value: isTargeted)
    }
}
