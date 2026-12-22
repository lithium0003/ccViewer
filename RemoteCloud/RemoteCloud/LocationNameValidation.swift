import Foundation

public enum LocationNameError: Error, Equatable, Sendable {
    case empty
    case reservedLocal
    case duplicate(existing: String)
}

public func normalizeLocationName(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
}

public func validateLocationName(_ raw: String, existingNames: [String]) -> Result<String, LocationNameError> {
    let name = normalizeLocationName(raw)
    guard !name.isEmpty else { return .failure(.empty) }
    guard name.caseInsensitiveCompare("Local") != .orderedSame else { return .failure(.reservedLocal) }
    if let existing = existingNames.first(where: { normalizeLocationName($0).caseInsensitiveCompare(name) == .orderedSame }) {
        return .failure(.duplicate(existing: existing))
    }
    return .success(name)
}

public func suggestedLocationName(base: String, existingNames: [String]) -> String {
    var candidate = normalizeLocationName(base)
    var n = 2
    while case .failure = validateLocationName(candidate, existingNames: existingNames) {
        candidate = "\(normalizeLocationName(base)) \(n)"
        n += 1
    }
    return candidate
}
