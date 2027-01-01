import SwiftUI
import WalnutCore

/// What the New Archive window is working on.
@MainActor
final class NewArchiveDraft: ObservableObject, Identifiable {
    nonisolated let id = UUID()
    @Published var items: [URL]
    @Published var name: String
    @Published var folder: URL

    init(items: [URL]) {
        self.items = items
        name = CreationTask.suggestedName(for: items)
        folder = items.first?.deletingLastPathComponent() ?? FileManager.default.homeDirectoryForCurrentUser
    }
}

struct NewArchiveView: View {
    @ObservedObject var draft: NewArchiveDraft
    var create: (NewArchive) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage(Preferences.newArchiveFormat) private var format = ArchiveOptions.Format.zip
    @State private var usesPassword = false
    @State private var password = ""
    @State private var repeated = ""
    @State private var hidesNames = true
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Form {
                HStack(spacing: 4) {
                    TextField("Name:", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                    Text("." + format.fileExtension).foregroundStyle(.secondary)
                }
                Picker("Format:", selection: $format) {
                    Text("ZIP").tag(ArchiveOptions.Format.zip)
                    Text("7z").tag(ArchiveOptions.Format.sevenZip)
                    Text("TAR.GZ").tag(ArchiveOptions.Format.tarGzip)
                }
                .pickerStyle(.segmented)
                hint(formatHint)
                LabeledContent("Save in:") {
                    HStack {
                        Text(FileManager.default.displayName(atPath: draft.folder.path))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(draft.folder.path)
                        Spacer()
                        Button("Change…", action: chooseFolder)
                            .accessibilityLabel("Change folder")
                    }
                }
                if format.allowsPassword {
                    Divider().padding(.vertical, 4)
                    Toggle("Protect with a password", isOn: $usesPassword)
                    if usesPassword { passwordFields }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    @ViewBuilder private var passwordFields: some View {
        SecureField("Password:", text: $password)
            .textFieldStyle(.roundedBorder)
            .focused($passwordFocused)
            // Only once the field is in the window. Otherwise the cursor stays in the name
            // field, and that's where the password would be typed.
            .onAppear { DispatchQueue.main.async { passwordFocused = true } }
        SecureField("Repeat:", text: $repeated)
            .textFieldStyle(.roundedBorder)
        if !repeated.isEmpty && repeated != password {
            Text("The passwords don’t match.").font(.callout).foregroundStyle(.red)
        }
        if format.canHideNames {
            Toggle("Also hide the file names", isOn: $hidesNames)
        }
        hint(passwordHint)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        draft.items.count == 1 ? "Compress “\(draft.items[0].lastPathComponent)”" : "Compress \(draft.items.count) items"
    }

    private var formatHint: String {
        switch format {
        case .zip: return "Opens on any computer."
        case .sevenZip: return "Usually the smallest, but slower to create. Opening it can need an app such as Walnut or 7-Zip."
        case .tarGzip: return "Common on Linux. Can’t have a password."
        }
    }

    private var passwordHint: String {
        let forgotten = "If you forget the password, nobody can open the archive, Walnut included."
        guard format == .zip else { return forgotten }
        return "File names stay visible. Finder may not open it, but Walnut, 7-Zip and similar apps can. " + forgotten
    }

    private var canCreate: Bool {
        CreationTask.cleanName(draft.name) != nil && (!needsPassword || (!password.isEmpty && password == repeated))
    }

    private var needsPassword: Bool { usesPassword && format.allowsPassword }

    private func submit() {
        guard canCreate else { return }
        let options = ArchiveOptions(
            format: format, password: needsPassword ? password : nil,
            hidesNames: needsPassword && format.canHideNames && hidesNames)
        create(NewArchive(items: draft.items, name: CreationTask.cleanName(draft.name) ?? "Archive", folder: draft.folder, options: options))
        password = ""
        repeated = ""
        dismiss()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = draft.folder
        panel.message = "Choose where to save the archive"
        panel.prompt = "Choose"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            FolderAccess.shared.remember(url)
            draft.folder = url
        }
    }
}
