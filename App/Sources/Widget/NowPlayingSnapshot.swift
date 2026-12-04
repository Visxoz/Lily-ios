import Foundation

/// The song the Now Playing widget shows, written by the app to the App Group's folder
nonisolated struct NowPlayingSnapshot: Codable, Equatable, Sendable {
    static let kind = "NowPlaying"
    static let file = "NowPlaying.json"

    var title: String
    var artist: String
    var isPlaying: Bool
    /// The artwork file's name in the same folder, set only once it is there
    var artwork: String?

    /// Nil without the group, as when the store dropped the widget or signed without it
    static let folder: URL? = {
        let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }
        // SideStore signs the group under a name of its own, so the profile has the real one
        let group = profile.flatMap(group(inProfile:)) ?? "group.local.lily.ios"
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }()

    /// The first App Group in a provisioning profile, whose plist sits inside its signature
    static func group(inProfile data: Data) -> String? {
        guard let start = data.firstRange(of: Data("<?xml".utf8)),
              let end = data[start.lowerBound...].firstRange(of: Data("</plist>".utf8)),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil),
              let entitlements = (plist as? [String: Any])?["Entitlements"] as? [String: Any]
        else { return nil }
        return (entitlements["com.apple.security.application-groups"] as? [String])?.first
    }
}
