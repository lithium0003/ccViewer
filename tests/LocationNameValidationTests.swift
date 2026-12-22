import Foundation

private func check(_ condition: Bool, _ message: String = "", line: Int = #line) {
    if !condition {
        print("FAIL line \(line): \(message)")
        exit(1)
    }
}

private func error(_ raw: String, _ existing: [String]) -> LocationNameError? {
    if case let .failure(e) = validateLocationName(raw, existingNames: existing) { return e }
    return nil
}

@main struct LocationNameValidationTests {
    static func main() {
        check(normalizeLocationName("  Drive \n") == "Drive")
        check(normalizeLocationName("\n\t") == "")
        check(normalizeLocationName("My Drive") == "My Drive", "inner spaces stay")

        let existing = ["Local", "WebDAV", "Work Drive"]
        check(error("", existing) == .empty)
        check(error("   \n", existing) == .empty)
        check(error("Local", []) == .reservedLocal)
        check(error(" local ", []) == .reservedLocal)
        check(error("WebDAV", existing) == .duplicate(existing: "WebDAV"))
        check(error("  webdav ", existing) == .duplicate(existing: "WebDAV"))
        check(error("work drive", existing) == .duplicate(existing: "Work Drive"))
        check(error("x", [" X "]) == .duplicate(existing: " X "), "existing names compared trimmed")
        check(validateLocationName("  WebDAV 2 ", existingNames: existing) == .success("WebDAV 2"))
        check(validateLocationName("Locale", existingNames: existing) == .success("Locale"))

        check(suggestedLocationName(base: "WebDAV", existingNames: []) == "WebDAV")
        check(suggestedLocationName(base: "WebDAV", existingNames: ["WebDAV"]) == "WebDAV 2")
        check(suggestedLocationName(base: "WebDAV", existingNames: ["WebDAV", "WebDAV 2"]) == "WebDAV 3")
        check(suggestedLocationName(base: "WebDAV", existingNames: ["webdav", "WEBDAV 2"]) == "WebDAV 3", "case-insensitive")
        check(suggestedLocationName(base: "WebDAV", existingNames: ["WebDAV", "WebDAV 3"]) == "WebDAV 2", "fills the first gap")
        check(suggestedLocationName(base: "Local", existingNames: []) == "Local 2", "reserved base")
        print("PASS location name validation")
    }
}
