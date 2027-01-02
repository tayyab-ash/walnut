import SwiftUI
import WalnutCore

struct SettingsView: View {
    /// The same for every tab. Keep the labels on the left short: macOS doesn't
    /// make room for a long one next to radio buttons, and it gets cut off.
    static let width: CGFloat = 520

    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            ExtractingSettings().tabItem { Label("Extracting", systemImage: "tray.and.arrow.up") }
            CreatingSettings().tabItem { Label("Creating", systemImage: "archivebox") }
        }
        .fixedSize()
    }
}

/// An explanation under a setting.
private struct Hint: View {
    var text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 360, alignment: .leading)   // leaves room at the edges
    }
}

struct GeneralSettings: View {
    @AppStorage(Preferences.theme) private var theme = Theme.system
    @AppStorage(Preferences.revealWhenDone) private var revealWhenDone = false
    @AppStorage(Preferences.playsSound) private var playsSound = false
    @AppStorage(Preferences.staysOpen) private var staysOpen = false
    @State private var allowedFolders = FolderAccess.shared.allowedFolders

    var body: some View {
        Form {
            Picker("Theme:", selection: $theme) {
                Text("System").tag(Theme.system)
                Text("Light").tag(Theme.light)
                Text("Dark").tag(Theme.dark)
            }
            .pickerStyle(.segmented)
            .onChange(of: theme) { $0.apply() }
            Divider().padding(.vertical, 4)
            Toggle("Show the result in Finder", isOn: $revealWhenDone)
            Toggle("Play a sound when everything is finished", isOn: $playsSound)
            Toggle("Keep Walnut open when finished", isOn: $staysOpen)
            Hint("Otherwise Walnut closes by itself after a job you started from Finder, unless something went wrong.")
            Divider().padding(.vertical, 4)
            LabeledContent("Allowed folders:") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(allowedFolders.isEmpty ? "None yet" : allowedFolders.count == 1 ? "1 folder" : "\(allowedFolders.count) folders")
                        .help(allowedFolders.joined(separator: "\n"))
                    Button("Forget All") {
                        FolderAccess.shared.forgetAll()
                        allowedFolders = []
                    }
                    .disabled(allowedFolders.isEmpty)
                }
            }
            Hint("Folders where you let Walnut save files. If you forget them, macOS asks again next time.")
        }
        .padding(24)
        .frame(width: SettingsView.width)
        .onAppear { allowedFolders = FolderAccess.shared.allowedFolders }
    }
}

struct ExtractingSettings: View {
    @AppStorage(Preferences.usesFixedFolder) private var usesFixedFolder = false
    @AppStorage(Preferences.fixedFolderPath) private var fixedFolderPath = ""
    @AppStorage(Preferences.skipsSingleFolder) private var skipsSingleFolder = false
    @AppStorage(Preferences.trashWhenDone) private var trashWhenDone = false
    @AppStorage(Preferences.browsesOnOpen) private var browsesOnOpen = false

    var body: some View {
        Form {
            Picker("Double-click:", selection: $browsesOnOpen) {
                Text("Extracts the archive").tag(false)
                Text("Shows what’s inside").tag(true)
            }
            .pickerStyle(.radioGroup)
            Hint("Also when you drop one on the Dock icon. Archives dropped on the window are always extracted.")
            Divider().padding(.vertical, 4)
            Picker("Extract to:", selection: destination) {
                Text("Same folder as the archive").tag(false)
                Text(fixedFolderPath.isEmpty ? "Another folder…" : folderName).tag(true)
            }
            .pickerStyle(.radioGroup)
            if usesFixedFolder {
                Button("Choose Folder…", action: chooseFolder)
                    .help(fixedFolderPath)
            }
            Divider().padding(.vertical, 4)
            Toggle("Skip the extra folder when it isn’t needed", isOn: $skipsSingleFolder)
            Hint("If an archive holds just one folder, you get that folder instead of a folder inside a folder.")
            Toggle("Move the archive to the Trash afterwards", isOn: $trashWhenDone)
            Hint("Only if everything was extracted.")
        }
        .padding(24)
        .frame(width: SettingsView.width)
    }

    private var folderName: String { FileManager.default.displayName(atPath: fixedFolderPath) }

    private var destination: Binding<Bool> {
        Binding(get: { usesFixedFolder }, set: { fixed in
            if fixed && fixedFolderPath.isEmpty { chooseFolder() } else { usesFixedFolder = fixed }
        })
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Choose where to put extracted files"
        panel.prompt = "Choose"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            FolderAccess.shared.remember(url)
            fixedFolderPath = url.path
            usesFixedFolder = true
        }
    }
}

struct CreatingSettings: View {
    @AppStorage(Preferences.newArchiveFormat) private var format = ArchiveOptions.Format.zip
    @AppStorage(Preferences.compression) private var compression = ArchiveOptions.Compression.normal

    var body: some View {
        Form {
            Picker("Format:", selection: $format) {
                Text("ZIP").tag(ArchiveOptions.Format.zip)
                Text("7z").tag(ArchiveOptions.Format.sevenZip)
                Text("TAR.GZ").tag(ArchiveOptions.Format.tarGzip)
            }
            .pickerStyle(.segmented)
            Hint("Walnut starts with this one, and remembers the last one you used.")
            Divider().padding(.vertical, 4)
            Picker("Compression:", selection: $compression) {
                Text("Fast").tag(ArchiveOptions.Compression.fast)
                Text("Normal").tag(ArchiveOptions.Compression.normal)
                Text("Smallest").tag(ArchiveOptions.Compression.smallest)
            }
            .pickerStyle(.segmented)
            Hint(compressionHint)
        }
        .padding(24)
        .frame(width: SettingsView.width)
    }

    private var compressionHint: String {
        switch compression {
        case .fast: return "Quick, but the archive is larger."
        case .normal: return "A good balance."
        case .smallest: return "Saves a little more space, but can take several times as long."
        }
    }
}
