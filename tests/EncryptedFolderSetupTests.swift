import Foundation

private func check(_ condition: Bool, _ message: String = "", line: Int = #line) {
    if !condition {
        print("FAIL line \(line): \(message)")
        exit(1)
    }
}

@main struct EncryptedFolderSetupTests {
    static func main() {
        check(formatFolderDisplayPath(storage: "DAV A", path: nil) == "DAV A: /")
        check(formatFolderDisplayPath(storage: "DAV A", path: "") == "DAV A: /")
        check(formatFolderDisplayPath(storage: "DAV A", path: "/") == "DAV A: /")
        check(formatFolderDisplayPath(storage: "DAV A", path: "DAV A:/vault") == "DAV A: /vault", "prefix not repeated")
        check(formatFolderDisplayPath(storage: "DAV A", path: "DAV A:/a/b") == "DAV A: /a/b")
        check(formatFolderDisplayPath(storage: "DAV A", path: "/a/b") == "DAV A: /a/b")
        check(formatFolderDisplayPath(storage: "DAV A", path: "vault") == "DAV A: /vault")
        check(formatFolderDisplayPath(storage: "DAV", path: "DAV A:/x") == "DAV: /DAV A:/x", "only the exact storage prefix is stripped")

        let expected: [EncryptedFolderFormat: (CloudStorages, String)] = [
            .carotDAV: (.CryptCarotDAV, "CarotDAV"),
            .rclone: (.CryptRclone, "CryptRclone"),
            .cryptomator: (.Cryptomator, "Cryptomator"),
            .gocryptfs: (.CryptGocryptfs, "gocryptfs"),
        ]
        check(EncryptedFolderFormat.allCases.count == expected.count)
        for format in EncryptedFolderFormat.allCases {
            check(format.cloudStorage == expected[format]?.0, "\(format) storage")
            check(format.displayName == expected[format]?.1, "\(format) name")
        }

        check(EncryptedFolderFormat.cryptomator.supportsVaultCreation)
        check(EncryptedFolderFormat.gocryptfs.supportsVaultCreation)
        check(!EncryptedFolderFormat.carotDAV.supportsVaultCreation)
        check(!EncryptedFolderFormat.rclone.supportsVaultCreation)

        let rclone = EncryptedFolderConfig.rclone(password: "p", salt: "s", filenameEncryption: "standard", suffix: ".bin", filenameEncoding: "base32")
        check(rclone == .rclone(password: "p", salt: "s", filenameEncryption: "standard", suffix: ".bin", filenameEncoding: "base32"))
        check(rclone != .rclone(password: "p", salt: "s", filenameEncryption: "off", suffix: ".bin", filenameEncoding: "base32"))
        check(rclone.format == .rclone)
        check(EncryptedFolderConfig.carotDAV(password: "p", filenameEncryption: true, header: "^_").format == .carotDAV)
        check(EncryptedFolderConfig.cryptomator(password: "p").format == .cryptomator)
        check(EncryptedFolderConfig.gocryptfs(password: "p", filenameEncryption: false).format == .gocryptfs)
        check(EncryptedFolderConfig.cryptomator(password: "a") != .cryptomator(password: "b"))

        check(EncryptedFolderValidationError.missingVaultConfig(format: "Cryptomator") == .missingVaultConfig(format: "Cryptomator"))
        check(EncryptedFolderValidationError.missingVaultConfig(format: "Cryptomator") != .invalidCredentials(format: "Cryptomator"))
        check(EncryptedFolderValidationError.missingVaultConfig(format: "Cryptomator").message.contains("not a Cryptomator folder"))
        check(EncryptedFolderValidationError.nonEmptyFolder(format: "Cryptomator").message.contains("not empty"))
        check(EncryptedFolderValidationError.vaultCreationFailed(format: "gocryptfs").message.contains("gocryptfs vault could not be created"))
        check(EncryptedFolderValidationError.invalidCredentials(format: "gocryptfs").message.contains("gocryptfs folder could not be unlocked"))
        check(EncryptedFolderValidationError.unreadableFolder("offline").message.contains("offline"))
        check(EncryptedFolderValidationError.incompatibleOptions("detail").message == "detail")
        check(!EncryptedFolderValidationError.missingBackingLocation.message.isEmpty)
        check(EncryptedFolderValidationError.missingBackingLocation.localizedDescription == EncryptedFolderValidationError.missingBackingLocation.message)

        check(missingVaultConfigError(format: .cryptomator, entryNames: ["d", "other"]) == .missingVaultConfig(format: "Cryptomator"))
        check(missingVaultConfigError(format: .cryptomator, entryNames: []) == .missingVaultConfig(format: "Cryptomator"), "empty folder is no vault")
        check(missingVaultConfigError(format: .cryptomator, entryNames: ["vault.cryptomator", "d"]) == nil)
        check(missingVaultConfigError(format: .cryptomator, entryNames: ["masterkey.cryptomator"]) == nil)
        check(missingVaultConfigError(format: .gocryptfs, entryNames: ["gocryptfs.diriv"]) == .missingVaultConfig(format: "gocryptfs"))
        check(missingVaultConfigError(format: .gocryptfs, entryNames: ["gocryptfs.conf"]) == nil)
        check(missingVaultConfigError(format: .carotDAV, entryNames: []) == nil, "CarotDAV has no config file")
        check(missingVaultConfigError(format: .rclone, entryNames: ["x"]) == nil, "rclone has no config file")

        check(nonEmptyVaultFolderError(format: .cryptomator, entryNames: []) == nil, "empty folder allows vault creation")
        check(nonEmptyVaultFolderError(format: .cryptomator, entryNames: ["existing.txt"]) == .nonEmptyFolder(format: "Cryptomator"))
        check(nonEmptyVaultFolderError(format: .gocryptfs, entryNames: []) == nil)
        check(nonEmptyVaultFolderError(format: .gocryptfs, entryNames: ["gocryptfs.conf"]) == .nonEmptyFolder(format: "gocryptfs"))

        let decodesPrefixed = { (name: String) in name.hasPrefix("^_") }
        check(undecodableNamesError(format: .carotDAV, entryNames: [], decodes: decodesPrefixed) == nil, "empty folder allowed")
        check(undecodableNamesError(format: .carotDAV, entryNames: ["plain.txt", "^_abc"], decodes: decodesPrefixed) == nil, "one decodable entry is enough")
        check(undecodableNamesError(format: .carotDAV, entryNames: ["plain.txt"], decodes: decodesPrefixed) == .invalidCredentials(format: "CarotDAV"))
        check(undecodableNamesError(format: .rclone, entryNames: ["a", "b"], decodes: { _ in false }) == .invalidCredentials(format: "CryptRclone"))

        check(gocryptfsOptionsError(featureFlags: ["GCMIV128", "HKDF", "PlaintextNames"], filenameEncryption: false) == nil)
        check(gocryptfsOptionsError(featureFlags: ["GCMIV128", "HKDF", "DirIV", "EMENames"], filenameEncryption: true) == nil)
        if case let .incompatibleOptions(detail)? = gocryptfsOptionsError(featureFlags: ["PlaintextNames"], filenameEncryption: true) {
            check(detail.contains("Turn off filename encryption"))
        } else {
            check(false, "PlaintextNames with filename encryption on must be reported")
        }
        if case let .incompatibleOptions(detail)? = gocryptfsOptionsError(featureFlags: ["EMENames"], filenameEncryption: false) {
            check(detail.contains("Turn on filename encryption"))
        } else {
            check(false, "encrypted names with filename encryption off must be reported")
        }

        check(suggestedLocationName(base: EncryptedFolderFormat.cryptomator.displayName, existingNames: ["Cryptomator"]) == "Cryptomator 2")
        print("PASS encrypted folder setup")
    }
}
