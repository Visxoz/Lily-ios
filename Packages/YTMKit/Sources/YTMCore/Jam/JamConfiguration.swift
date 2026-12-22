import Foundation

public enum JamConfiguration {
    // Check both sites before switching on a private test build
    public static let enabled = false
    static let relayHost = "jam.visx.red"
    static let pageHost = "visxoz.github.io"
    static let pagePath = "/Lily-ios/jam/"
}

extension JamInvite {
    private static let appPrefix = "lily://jam/"
    private static let pageOrigin = "https://\(JamConfiguration.pageHost)"
    private static let pageSuffix = JamConfiguration.pagePath + "#"
    private static let pageMarker = JamConfiguration.pagePath.dropLast().lowercased()

    public static let invitePage = pageOrigin + JamConfiguration.pagePath
    public var appLink: String { Self.appPrefix + code }
    public var shareLink: String { Self.invitePage + "#" + code }

    static func link(_ text: Substring) -> JamInvite? {
        let prefixLength = text.utf8.count - codeLength
        switch prefixLength {
        case appPrefix.utf8.count:
            guard text.prefix(prefixLength).lowercased() == appPrefix else { return nil }
        case pageOrigin.utf8.count + pageSuffix.utf8.count:
            // The project path is case-sensitive, even when the host is written in capitals
            guard text.prefix(pageOrigin.count).lowercased() == pageOrigin,
                  text.dropFirst(pageOrigin.count).hasPrefix(pageSuffix) else { return nil }
        default:
            return nil
        }
        return JamInvite(String(text.dropFirst(prefixLength)))
    }

    /// Catch incomplete pastes before suggestions, recent searches or Siri can keep them
    public static func isPrivateText(_ text: String) -> Bool {
        guard text.utf8.count >= 5 else { return false }
        if containsInvite(text) { return true }
        var candidate = text
        // Some apps wrap a link twice. A stray percent sign outside it mustn't hide the invite
        for _ in 0..<2 {
            guard candidate.contains("%") else { break }
            let decoded = candidate.removingPercentEncoding ?? candidate.replacing(/%[0-9a-fA-F]{2}/) {
                String($0.output).removingPercentEncoding ?? " "
            }
            guard decoded != candidate else { break }
            if containsInvite(decoded) { return true }
            candidate = decoded
        }
        return false
    }

    private static func containsInvite(_ text: String) -> Bool {
        if text.contains("/") {
            let lower = text.lowercased()
            if lower.contains("lily://jam") || lower.contains("/jam#") || lower.contains("/jam/#") { return true }
            if lower.contains(pageMarker) || lower.contains(JamConfiguration.pageHost + "/jam") { return true }
        }
        // A message can contain the bare code alongside a friend's instructions
        guard text.utf8.count >= codeLength else { return false }
        // The version byte fixes the first two characters' range and 49 bytes leave two final bits
        return text.contains(/A[Q-Za-f][A-Za-z0-9_-]{63}[AQgw]/)
    }
}
