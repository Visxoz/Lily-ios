import Foundation

/// The song the Now Playing widget shows, written by the app to the App Group's folder
nonisolated struct NowPlayingSnapshot: Codable, Equatable, Sendable {
    static let kind = "NowPlaying"
    static let playPauseKind = "PlayPause"
    static let file = "NowPlaying.json"

    var title: String
    var artist: String
    var isPlaying: Bool
    /// The artwork file's name in the same folder, set only once it is there
    var artwork: String?
    var timing: Timing?
    /// Plays on past the song's end with nothing to reload the widget, as in a loop or while casting
    var playsOn: Bool?

    /// The song's place as a span of time, so the widget runs its bar without waking
    nonisolated struct Timing: Codable, Equatable, Sendable {
        var start: Date
        var end: Date
        /// Where it stands, nil while it plays on
        var paused: Date?
        /// The song's length, nil off normal speed where the widget's clock isn't the song's
        var total: String?

        /// Nil while the length is unknown, or a day or more, which only a garbled one is
        init?(elapsed: Double, length: Double, total: @autoclosure () -> String, speed: Double, running: Bool) {
            guard length > 0, length < 86_400, speed > 0 else { return nil }
            let offset = min(max(elapsed, 0), length) / speed
            // To the quarter second, and held from a fixed start, so the same place twice compares equal
            start = running
                ? Date(timeIntervalSinceReferenceDate: ((Date.now.timeIntervalSinceReferenceDate - offset) * 4).rounded() / 4)
                : Date(timeIntervalSinceReferenceDate: 0)
            end = start + length / speed
            paused = running ? nil : min(start + (offset * 4).rounded() / 4, end)
            self.total = speed == 1 ? total() : nil
        }
    }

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
