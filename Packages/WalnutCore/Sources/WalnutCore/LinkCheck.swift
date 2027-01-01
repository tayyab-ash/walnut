import Foundation

enum LinkCheck {
    /// Follows a link the way the system would, and reports whether every step
    /// stays inside the folder. Text comparison isn't enough: "a/.." is not
    /// where it looks if "a" is itself a link.
    /// - Parameter readLink: the target if there is a link at this path, or nil.
    static func staysInside(parent: [String], target: String, readLink: (String) -> String?) -> Bool {
        if target.isEmpty || EntryPath.isAbsolute(target) { return false }
        var position = parent
        var remaining = Array(target.split(separator: "/").map(String.init).reversed())
        var followed = 0
        while let part = remaining.popLast() {
            if part == "." { continue }
            if part == ".." {
                if position.isEmpty { return false }
                position.removeLast()
                continue
            }
            position.append(part)
            guard let next = readLink(position.joined(separator: "/")) else { continue }
            followed += 1
            guard followed <= 64, !next.hasPrefix("/") else { return false }
            position.removeLast()
            remaining += next.split(separator: "/").map(String.init).reversed()
        }
        return true
    }
}
