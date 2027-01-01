import CArchive
import Foundation
import SevenZip

/// Versions of the bundled libraries, as they report them.
public enum Libraries {
    public static let libarchive = part(after: "libarchive ")
    public static let liblzma = part(after: "liblzma/")
    public static let sevenZip = String(cString: w7z_version())

    private static func part(after label: String) -> String {
        let details = String(cString: archive_version_details())
        guard let range = details.range(of: label) else { return "" }
        return String(details[range.upperBound...].prefix { $0 != " " })
    }
}
