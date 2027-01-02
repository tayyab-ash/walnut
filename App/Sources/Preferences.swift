import AppKit
import WalnutCore

/// Keys shared between the settings window and the queue.
enum Preferences {
    static let theme = "theme"
    static let usesFixedFolder = "usesFixedFolder"
    static let fixedFolderPath = "fixedFolderPath"
    static let skipsSingleFolder = "skipsSingleFolder"
    static let trashWhenDone = "trashWhenDone"
    static let newArchiveFormat = "newArchiveFormat"
    static let compression = "compression"
    static let revealWhenDone = "revealWhenDone"
    static let playsSound = "playsSound"
    static let staysOpen = "staysOpen"
    static let browsesOnOpen = "browsesOnOpen"
}

enum Theme: String, CaseIterable {
    case system, light, dark

    static var saved: Theme { UserDefaults.standard.string(forKey: Preferences.theme).flatMap(Theme.init) ?? .system }

    /// Covers every window, panel and alert at once. Nil follows macOS, also
    /// when it switches by itself in the evening.
    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// The settings an archive is extracted or created with. Everything is off
/// until the user turns it on.
struct ExtractionSettings {
    /// Nil means next to the archive.
    var fixedFolder: URL?
    var skipsSingleFolder = false
    var trashWhenDone = false
    var compression = ArchiveOptions.Compression.normal
    var revealWhenDone = false
    var playsSound = false
    /// Even when Finder started Walnut. Otherwise it then closes by itself.
    var staysOpen = false
    var limits = ExtractionLimits()

    init() {}

    init(defaults: UserDefaults) {
        if defaults.bool(forKey: Preferences.usesFixedFolder),
           let path = defaults.string(forKey: Preferences.fixedFolderPath), !path.isEmpty {
            fixedFolder = URL(fileURLWithPath: path, isDirectory: true)
        }
        skipsSingleFolder = defaults.bool(forKey: Preferences.skipsSingleFolder)
        trashWhenDone = defaults.bool(forKey: Preferences.trashWhenDone)
        compression = defaults.string(forKey: Preferences.compression).flatMap(ArchiveOptions.Compression.init) ?? .normal
        revealWhenDone = defaults.bool(forKey: Preferences.revealWhenDone)
        playsSound = defaults.bool(forKey: Preferences.playsSound)
        staysOpen = defaults.bool(forKey: Preferences.staysOpen)
    }
}
