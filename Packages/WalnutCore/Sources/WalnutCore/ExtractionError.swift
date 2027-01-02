import Foundation

public enum ExtractionError: Error, Equatable {
    case damaged
    case unsupportedFormat
    /// The format is known but this archive uses something we can't decode.
    case unsupportedFeature(String)
    /// An encrypted archive in a format we can't decrypt ("7z", "RAR").
    case encryptionUnsupported(format: String)
    case splitArchive
    case wrongPassword
    /// Decrypting gave bad data, and the format can't say which it is.
    case wrongPasswordOrDamaged
    case diskFull
    case noPermission(path: String)
    case archiveMissing
    /// The archive isn't the one that was listed any more.
    case archiveChanged
    case tooManyItems
    /// A link was all that was wanted, and it leads somewhere else.
    case linkLeadsAway(name: String)
    /// The folder chosen in Settings is gone.
    case destinationMissing(name: String)
    /// The archive tried to write outside its own folder.
    case unsafePath(String)
    case cannotRead(reason: String)
    case cannotWrite(name: String, reason: String)
    /// A file couldn't be put into a new archive.
    case cannotAdd(name: String, reason: String)
    case cannotCreate(reason: String)
    case cancelled
}

extension ExtractionError: LocalizedError {
    /// Short headline.
    public var errorDescription: String? {
        switch self {
        case .damaged: return "The archive is damaged"
        case .unsupportedFormat: return "This type of file isn’t supported"
        case .unsupportedFeature: return "This archive isn’t supported"
        case .encryptionUnsupported(let format): return "Encrypted \(format) archives aren’t supported"
        case .splitArchive: return "Split archives aren’t supported"
        case .wrongPassword: return "The password is wrong"
        case .wrongPasswordOrDamaged: return "The archive couldn’t be decrypted"
        case .diskFull: return "There isn’t enough disk space"
        case .noPermission: return "Walnut doesn’t have permission"
        case .archiveMissing: return "The archive can’t be found"
        case .archiveChanged: return "The archive has changed"
        case .tooManyItems: return "This archive has too many items to show"
        case .linkLeadsAway: return "This is only a link"
        case .destinationMissing: return "The destination folder can’t be found"
        case .unsafePath: return "This archive is unsafe"
        case .cannotRead: return "The archive can’t be read"
        case .cannotWrite: return "A file couldn’t be saved"
        case .cannotAdd: return "A file couldn’t be added"
        case .cannotCreate: return "The archive couldn’t be created"
        case .cancelled: return "Cancelled"
        }
    }

    /// One or two sentences saying what happened and what to do.
    public var failureReason: String? {
        switch self {
        case .damaged:
            return "Some of its contents are missing or don’t match their checksums. Try downloading or copying it again."
        case .unsupportedFormat:
            return "Walnut opens ZIP, 7z, RAR, ISO, TAR and TAR.GZ archives."
        case .unsupportedFeature(let detail):
            return detail
        case .encryptionUnsupported(let format):
            return "Walnut can’t decrypt \(format) archives, even with the right password."
        case .splitArchive:
            return "This is one part of an archive that was split into several files. Walnut can only open single-file archives."
        case .wrongPassword:
            return "Try again and check for capital letters."
        case .wrongPasswordOrDamaged:
            return "Either the password is wrong or the archive is damaged."
        case .diskFull:
            return "Free up some space, or choose another destination in Settings."
        case .noPermission(let path):
            return "Walnut can’t access “\(path)”. Allow access to the folder, or choose another destination in Settings."
        case .archiveMissing:
            return "It may have been moved, renamed or deleted."
        case .archiveChanged:
            return "It was changed since you opened it here. Close this window and open it again."
        case .tooManyItems:
            return "You can still extract all of it."
        case .linkLeadsAway(let name):
            return "“\(name)” points to another item, and would lead nowhere by itself. Take out the item it points to, or the folder that holds both."
        case .destinationMissing(let name):
            return "“\(name)” may have been moved or deleted, or its disk isn’t connected. Choose a folder again in Settings."
        case .unsafePath(let path):
            return "It contains an item that points outside its own folder (“\(path)”). Nothing was extracted."
        case .cannotRead(let reason):
            return reason
        case .cannotCreate(let reason):
            return reason
        case .cannotWrite(let name, let reason), .cannotAdd(let name, let reason):
            return "“\(name)”: \(reason)"
        case .cancelled:
            return nil
        }
    }

    /// True if a different decoder might succeed.
    var isLimitOfDecoder: Bool {
        switch self {
        case .encryptionUnsupported, .unsupportedFeature, .unsupportedFormat: return true
        default: return false
        }
    }

    static func opening(_ archive: URL, errno code: Int32) -> ExtractionError {
        switch code {
        case ENOENT: return .archiveMissing
        case EACCES, EPERM: return .noPermission(path: archive.lastPathComponent)
        default: return .cannotRead(reason: String(cString: strerror(code)) + ".")
        }
    }

    static func adding(_ name: String, errno code: Int32) -> ExtractionError {
        switch code {
        case EACCES, EPERM: return .cannotAdd(name: name, reason: "Walnut doesn’t have permission to read it.")
        case ENOENT: return .cannotAdd(name: name, reason: "It was moved or deleted.")
        default: return .cannotAdd(name: name, reason: String(cString: strerror(code)) + ".")
        }
    }

    /// Maps a failed file operation to the clearest error.
    static func writing(_ name: String, errno code: Int32) -> ExtractionError {
        switch code {
        case ENOSPC, EDQUOT: return .diskFull
        case EACCES, EPERM, EROFS: return .noPermission(path: name)
        case ENAMETOOLONG: return .cannotWrite(name: name, reason: "The name is too long.")
        case EFBIG: return .cannotWrite(name: name, reason: "The file is too large for this disk.")
        default: return .cannotWrite(name: name, reason: String(cString: strerror(code)) + ".")
        }
    }
}
