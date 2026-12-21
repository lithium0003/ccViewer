import Foundation

public enum EncryptedFolderFormat: String, CaseIterable, Identifiable, Equatable, Sendable {
    case carotDAV
    case rclone
    case cryptomator
    case gocryptfs

    public var id: String { rawValue }

    public var cloudStorage: CloudStorages {
        switch self {
        case .carotDAV: .CryptCarotDAV
        case .rclone: .CryptRclone
        case .cryptomator: .Cryptomator
        case .gocryptfs: .CryptGocryptfs
        }
    }

    public var displayName: String {
        switch self {
        case .carotDAV: "CarotDAV"
        case .rclone: "CryptRclone"
        case .cryptomator: "Cryptomator"
        case .gocryptfs: "gocryptfs"
        }
    }

    public var supportsVaultCreation: Bool {
        switch self {
        case .cryptomator, .gocryptfs: true
        case .carotDAV, .rclone: false
        }
    }
}

public enum EncryptedFolderConfig: Equatable, Sendable {
    case carotDAV(password: String, filenameEncryption: Bool, header: String)
    case rclone(password: String, salt: String, filenameEncryption: String, suffix: String, filenameEncoding: String)
    case cryptomator(password: String)
    case gocryptfs(password: String, filenameEncryption: Bool)

    public var format: EncryptedFolderFormat {
        switch self {
        case .carotDAV: .carotDAV
        case .rclone: .rclone
        case .cryptomator: .cryptomator
        case .gocryptfs: .gocryptfs
        }
    }
}

public enum EncryptedFolderValidationError: Error, Equatable, Sendable, LocalizedError {
    case missingBackingLocation
    case unreadableFolder(String)
    case missingVaultConfig(format: String)
    case nonEmptyFolder(format: String)
    case vaultCreationFailed(format: String)
    case invalidCredentials(format: String)
    case incompatibleOptions(String)

    public var message: String {
        switch self {
        case .missingBackingLocation:
            String(localized: "Choose the location that holds the encrypted folder.")
        case let .unreadableFolder(detail):
            String(localized: "The folder could not be read: \(detail)")
        case let .missingVaultConfig(format):
            String(localized: "This folder is not a \(format) folder: its configuration file is missing. Choose the folder that contains it.")
        case let .nonEmptyFolder(format):
            String(localized: "This folder is not empty. Choose an empty folder to create a new \(format) vault.")
        case let .vaultCreationFailed(format):
            String(localized: "The \(format) vault could not be created. Check write permissions on the folder and try again.")
        case let .invalidCredentials(format):
            String(localized: "The \(format) folder could not be unlocked. Check the password and options, then try again.")
        case let .incompatibleOptions(detail):
            detail
        }
    }

    public var errorDescription: String? { message }
}

/// "DAV A: /vault" for a folder of storage "DAV A", whether or not path already starts with "DAV A:".
public func formatFolderDisplayPath(storage: String, path: String?) -> String {
    var rest = path ?? ""
    if rest.hasPrefix("\(storage):") {
        rest.removeFirst(storage.count + 1)
    }
    if !rest.hasPrefix("/") {
        rest = "/" + rest
    }
    return "\(storage): \(rest)"
}

/// Opening a folder never creates a vault, so the format's configuration file must already be there.
public func missingVaultConfigError(format: EncryptedFolderFormat, entryNames: [String]) -> EncryptedFolderValidationError? {
    let required: Set<String> = switch format {
    case .cryptomator: ["vault.cryptomator", "masterkey.cryptomator"]
    case .gocryptfs: ["gocryptfs.conf"]
    case .carotDAV, .rclone: []
    }
    guard !required.isEmpty, required.isDisjoint(with: entryNames) else { return nil }
    return .missingVaultConfig(format: format.displayName)
}

/// Creating a vault requires an empty folder so it never overwrites an existing vault or mixes with existing files.
public func nonEmptyVaultFolderError(format: EncryptedFolderFormat, entryNames: [String]) -> EncryptedFolderValidationError? {
    guard !entryNames.isEmpty else { return nil }
    return .nonEmptyFolder(format: format.displayName)
}

/// An empty folder is fine; a folder of names none of which decrypt means wrong credentials or options.
public func undecodableNamesError(format: EncryptedFolderFormat, entryNames: [String], decodes: (String) -> Bool) -> EncryptedFolderValidationError? {
    guard !entryNames.isEmpty, !entryNames.contains(where: decodes) else { return nil }
    return .invalidCredentials(format: format.displayName)
}

/// The folder's gocryptfs.conf decides whether names are encrypted; a different user choice is reported, not overwritten.
public func gocryptfsOptionsError(featureFlags: [String], filenameEncryption: Bool) -> EncryptedFolderValidationError? {
    let plaintextNames = featureFlags.contains("PlaintextNames")
    if plaintextNames && filenameEncryption {
        return .incompatibleOptions(String(localized: "This gocryptfs folder stores plain file names. Turn off filename encryption and try again."))
    }
    if !plaintextNames && !filenameEncryption {
        return .incompatibleOptions(String(localized: "This gocryptfs folder encrypts file names. Turn on filename encryption and try again."))
    }
    return nil
}
