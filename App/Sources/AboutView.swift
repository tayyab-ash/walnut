import SwiftUI
import WalnutCore

struct AboutView: View {
    @State private var showsLicenses = false

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 10) {
                Image("WalnutMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
                Image("Wordmark")
                    .foregroundStyle(.primary)
                    .accessibilityLabel("Walnut")
                Text("Version \(Self.version)")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Text("Opens and creates archives, safely.")
            Text("Everything happens on your Mac. Walnut has no network access, no accounts and no tracking, and never saves your passwords.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 5) {
                ForEach(Self.formats, id: \.0) { name, formats in
                    GridRow {
                        Text(name).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text(formats)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.callout)
            Divider()
            VStack(spacing: 5) {
                Text("Built with libarchive \(Libraries.libarchive), 7-Zip \(Libraries.sevenZip) and liblzma \(Libraries.liblzma).")
                Text("7-Zip is covered by the GNU LGPL. Its RAR code is based on unRAR and may not be used to develop a RAR (WinRAR) compatible archiver.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            Button("Licenses…") { showsLicenses = true }
        }
        .padding(26)
        .frame(width: 380)
        .sheet(isPresented: $showsLicenses) { LicensesView() }
    }

    static let formats = [
        ("Opens", "ZIP, 7z, RAR, ISO, TAR, TAR.GZ"),
        ("Creates", "ZIP, 7z, TAR.GZ"),
        ("Passwords", "ZIP, 7z, and opening RAR"),
    ]

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
}

struct LicensesView: View {
    struct License: Identifiable {
        let id: String   // file name
        let title: String
    }

    static let all = [
        License(id: "libarchive-COPYING", title: "libarchive"),
        License(id: "7zip-License", title: "7-Zip"),
        License(id: "7zip-LGPL-2.1", title: "7-Zip: GNU LGPL 2.1"),
        License(id: "7zip-unRAR-license", title: "7-Zip: unRAR"),
        License(id: "xz-COPYING", title: "liblzma (XZ Utils)"),
        License(id: "xz-COPYING.0BSD", title: "liblzma: 0BSD"),
    ]

    static func text(of id: String) -> String? {
        guard let url = Bundle.main.url(forResource: id, withExtension: "txt", subdirectory: "licenses"),
              let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var selected = LicensesView.all[0].id

    var body: some View {
        VStack(spacing: 12) {
            Picker("License:", selection: $selected) {
                ForEach(Self.all) { Text($0.title).tag($0.id) }
            }
            ScrollView {
                Text(Self.text(of: selected) ?? "This license is missing from the app.")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .id(selected)   // back to the top for each one
            .background(Color(nsColor: .textBackgroundColor))
            .border(Color(nsColor: .separatorColor))
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560, height: 440)
    }
}

/// Help > Walnut Help. Without it, macOS says that help isn't available.
struct HelpView: View {
    static let topics = [
        ("tray.and.arrow.up", "Open an archive", "Drop it on the window or the Dock icon. Its contents appear in a new folder next to it. Nothing is ever replaced."),
        ("list.bullet.indent", "Look inside an archive", "Right-click it in Finder and choose Services > Browse with Walnut, or choose File > Browse Archive. Drag out what you need, or press Space to preview a file."),
        ("archivebox", "Make an archive", "Drop files or folders that aren’t archives, or choose File > New Archive. ZIP and 7z can have a password."),
        ("cursorarrow.click.2", "Right-click in Finder", "Select files, right-click, and choose Services > Compress with Walnut. If it’s missing, turn it on in System Settings > Keyboard > Keyboard Shortcuts > Services."),
        ("doc.badge.gearshape", "Open archives with a double-click", "In Finder, select an archive and choose File > Get Info. Under “Open with”, pick Walnut and click Change All."),
        ("folder.badge.questionmark", "Why does macOS ask about folders?", "Walnut can only save where you allow it. You’re asked once per folder. Allowing a folder also covers everything inside it."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Self.topics, id: \.1) { symbol, title, text in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: symbol)
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).fontWeight(.semibold)
                        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}
