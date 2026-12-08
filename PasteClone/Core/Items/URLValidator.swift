import Foundation

enum URLValidationResult: Equatable, Sendable {
    case valid(URL)
    case invalid(String)
}

enum URLValidator {
    static func validate(_ raw: String) -> URLValidationResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid("Invalid URL (must be http:// or https:// with host)")
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return .invalid("Invalid URL (cannot contain whitespace)")
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              host != ".",
              let url = components.url else {
            return .invalid("Invalid URL (must be http:// or https:// with host)")
        }
        return .valid(url)
    }
}
