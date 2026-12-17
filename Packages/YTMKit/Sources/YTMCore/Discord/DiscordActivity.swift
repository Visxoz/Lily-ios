import Foundation

public struct DiscordActivity: Equatable, Sendable {
    static let defaultName = "Lily"
    static let youtubeMusicName = "YouTube Music"
    static let buttonTitle = "Listen on YouTube Music"

    private static let artworkDomains = ["ytimg.com", "googleusercontent.com", "ggpht.com"]
    private static let safeYTVideoThumbnails: Set<String> = [
        "default.jpg", "mqdefault.jpg", "hqdefault.jpg", "sddefault.jpg", "maxresdefault.jpg",
    ]
    private static let maxFieldUnits = 128
    /// Keeps the external-assets request small and its proxied key inside maxAssetKeyLength
    private static let maxArtworkURLLength = 256
    /// Discord's limit on an activity asset key, the whole `mp:` string in UTF-16 units
    private static let maxAssetKeyLength = 313
    private static let filler = "\u{3164}"
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    let applicationID: String
    let name: String
    let type: Int
    let createdAt: Int64
    let statusDisplayType: Int
    let details: String
    let detailsURL: String?
    let state: String?
    let largeImage: String?
    let largeText: String?
    let startTimestamp: Int64?
    let endTimestamp: Int64?
    let buttons: [String]
    let buttonURLs: [String]

    private struct Formatted {
        let name: String
        let statusDisplayType: Int
        let details: String
        let detailsURL: String?
        let state: String?
        let largeText: String?
        let buttonLabel: String?
        let showsTimestamps: Bool
    }

    /// Normalises a custom activity name to Discord's 128 UTF-16 unit limit without splitting surrogate pairs
    public static func normaliseAppName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf16.count > maxFieldUnits else { return trimmed }
        return utf16Prefix(trimmed, maxUnits: maxFieldUnits).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Clamps text to Discord's UTF-16 field limits without splitting surrogate pairs
    static func clampUTF16(_ text: String, maxUnits: Int = maxFieldUnits, minUnits: Int = 2) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxUnits > 0 else { return "" }
        var output = trimmed
        var units = output.utf16.count
        if units > maxUnits {
            let prefix = utf16Prefix(output, maxUnits: max(maxUnits - 1, 0))
            output = prefix.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            units = output.utf16.count
        }
        let targetMin = min(minUnits, maxUnits)
        if units < targetMin {
            output += String(repeating: filler, count: targetMin - units)
        }
        return output
    }

    private static func utf16Prefix(_ text: String, maxUnits: Int) -> String {
        guard maxUnits > 0 else { return "" }
        var units = 0
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let count = text[index..<next].utf16.count
            if units + count > maxUnits { break }
            units += count
            index = next
        }
        if index > text.startIndex { return String(text[..<index]) }
        // Oversized grapheme clusters fall back to unicode scalars so we never produce an empty prefix or split surrogates
        let scalars = text.unicodeScalars
        var scalarIndex = scalars.startIndex
        while scalarIndex < scalars.endIndex {
            let count = scalars[scalarIndex].utf16.count
            if units + count > maxUnits { break }
            units += count
            scalars.formIndex(after: &scalarIndex)
        }
        return String(scalars[..<scalarIndex])
    }

    /// The mp:external/ key for an external-assets path, nil unless it is one, short enough and free of control characters
    static func assetKey(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("external/"), trimmed.count > "external/".count,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        let key = "mp:" + trimmed
        return key.utf16.count <= maxAssetKeyLength ? key : nil
    }

    /// Validates, resizes and normalises artwork URLs for Discord's external-assets lookup
    static func artworkURL(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let resized = Thumbnail.resized(trimmed, edge: 512)
        guard let url = URL(string: resized),
              url.scheme?.lowercased() == "https",
              let host = url.host()?.lowercased(),
              !host.isEmpty,
              artworkDomains.contains(where: { HostAllowlist.isHost(host, within: $0) })
        else { return nil }
        let normalised = normaliseYTVideoThumbnail(url, host: host) ?? resized
        guard normalised.utf16.count <= maxArtworkURLLength else { return nil }
        return normalised
    }

    /// Strips signed crop/cache-buster queries on standard YouTube video thumbnails so cache keys stay stable
    private static func normaliseYTVideoThumbnail(_ url: URL, host: String) -> String? {
        guard HostAllowlist.isHost(host, within: "ytimg.com"), url.query != nil else { return nil }
        let parts = url.pathComponents
        guard parts.count == 4, parts[0] == "/", parts[1] == "vi",
              parts[2].isYouTubeIDText, safeYTVideoThumbnails.contains(parts[3]),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, !items.isEmpty,
              items.allSatisfy({ $0.name == "sqp" || $0.name == "rs" })
        else { return nil }
        components.queryItems = nil
        return components.string
    }

    static func isEligible(track: DiscordTrack, preferences: DiscordPreferences) -> Bool {
        guard !track.isLocal, !track.isUpload else { return false }
        if track.isEpisode, preferences.hideEpisodes { return false }
        if !track.isPlaying, !preferences.showWhenPaused { return false }
        return !track.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func build(
        for track: DiscordTrack, preferences: DiscordPreferences, largeImage: String?, now: Date
    ) -> DiscordActivity? {
        guard isEligible(track: track, preferences: preferences) else { return nil }
        let formatted = format(track: track, preferences: preferences)
        guard !formatted.details.isEmpty else { return nil }
        let timestamps = formatted.showsTimestamps ? computeTimestamps(for: track, now: now) : nil
        let buttons: [String]
        let buttonURLs: [String]
        if let label = formatted.buttonLabel, let url = formatted.detailsURL {
            buttons = [label]
            buttonURLs = [url]
        } else {
            buttons = []
            buttonURLs = []
        }
        return DiscordActivity(
            applicationID: DiscordPresenceService.applicationID,
            name: formatted.name,
            type: 2,
            createdAt: Int64((now.timeIntervalSince1970 * 1000).rounded()),
            statusDisplayType: formatted.statusDisplayType,
            details: formatted.details,
            detailsURL: formatted.detailsURL,
            state: formatted.state,
            largeImage: largeImage,
            largeText: formatted.largeText,
            startTimestamp: timestamps?.start,
            endTimestamp: timestamps?.end,
            buttons: buttons,
            buttonURLs: buttonURLs
        )
    }

    public static func preview(for track: DiscordTrack, preferences: DiscordPreferences) -> DiscordPreview {
        let formatted = format(track: track, preferences: preferences)
        let details = formatted.details.isEmpty ? formatted.name : formatted.details
        let target = switch preferences.displayStyle {
        case .song: details
        case .artist: formatted.state ?? formatted.name
        case .app, .youtubeMusic: formatted.name
        }
        return DiscordPreview(
            header: String(localized: "Listening to \(target)"),
            details: details,
            state: formatted.state,
            largeText: formatted.largeText,
            buttonLabel: formatted.buttonLabel,
            showsTimestamps: formatted.showsTimestamps
        )
    }

    /// Treats two activities as equal when only their timestamps drifted by a couple of seconds
    static func equivalent(_ lhs: DiscordActivity?, _ rhs: DiscordActivity?, driftSeconds: Double = 2.0) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        guard lhs.applicationID == rhs.applicationID,
              lhs.name == rhs.name,
              lhs.type == rhs.type,
              lhs.statusDisplayType == rhs.statusDisplayType,
              lhs.details == rhs.details,
              lhs.detailsURL == rhs.detailsURL,
              lhs.state == rhs.state,
              lhs.largeImage == rhs.largeImage,
              lhs.largeText == rhs.largeText,
              lhs.buttons == rhs.buttons,
              lhs.buttonURLs == rhs.buttonURLs
        else { return false }
        switch (lhs.startTimestamp, lhs.endTimestamp, rhs.startTimestamp, rhs.endTimestamp) {
        case (nil, nil, nil, nil):
            return true
        case (let lStart?, let lEnd?, let rStart?, let rEnd?):
            let tolerance = Int64((max(driftSeconds, 0) * 1000).rounded())
            return abs(lStart - rStart) <= tolerance && abs(lEnd - rEnd) <= tolerance
        default:
            return false
        }
    }

    private static func format(track: DiscordTrack, preferences: DiscordPreferences) -> Formatted {
        let rawName = preferences.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = rawName.isEmpty ? defaultName : clampUTF16(rawName)
        let name = preferences.displayStyle == .youtubeMusic ? youtubeMusicName : baseName
        let statusDisplayType = switch preferences.displayStyle {
        case .song: 2
        case .artist: 1
        case .app, .youtubeMusic: 0
        }
        let trimmedTitle = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let details: String
        if trimmedTitle.isEmpty {
            details = ""
        } else if let speedBadge = formatSpeed(track.speed) {
            let badge = " [\(speedBadge)x]"
            let titleBudget = 128 - badge.utf16.count
            if titleBudget >= 2 {
                let clampedTitle = clampUTF16(trimmedTitle, maxUnits: titleBudget, minUnits: 1)
                details = clampUTF16(clampedTitle + badge)
            } else {
                details = clampUTF16(trimmedTitle)
            }
        } else {
            details = clampUTF16(trimmedTitle)
        }
        let stateText = clampUTF16(track.artists)
        let state = stateText.isEmpty ? nil : stateText
        let detailsURL = watchURL(for: track.id)
        let largeText: String?
        if !track.isPlaying {
            largeText = "Paused"
        } else if let album = track.album {
            let clamped = clampUTF16(album)
            largeText = clamped.isEmpty ? nil : clamped
        } else {
            largeText = nil
        }
        let buttonLabel = preferences.showButton && detailsURL != nil ? buttonTitle : nil
        // Hide progress timestamps while buffering so Discord doesn't drift ahead of a stalled track
        let showsTimestamps = track.isPlaying && !track.isBuffering && track.duration > 0 && track.duration.isFinite
        return Formatted(
            name: name,
            statusDisplayType: statusDisplayType,
            details: details,
            detailsURL: detailsURL,
            state: state,
            largeText: largeText,
            buttonLabel: buttonLabel,
            showsTimestamps: showsTimestamps
        )
    }

    private static func formatSpeed(_ speed: Double) -> String? {
        guard speed >= 0.05, speed.isFinite, abs(speed - 1.0) > 0.01 else { return nil }
        var text = String(format: "%.2f", locale: posixLocale, speed)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    private static func watchURL(for id: String) -> String? {
        guard (1...64).contains(id.utf8.count), id.isYouTubeIDText else { return nil }
        return "https://music.youtube.com/watch?v=\(id)"
    }

    private static func computeTimestamps(for track: DiscordTrack, now: Date) -> (start: Int64, end: Int64)? {
        guard !track.isBuffering, track.duration > 0, track.duration.isFinite else { return nil }
        let rawRate = track.speed > 0 && track.speed.isFinite ? track.speed : 1.0
        let rate = min(max(rawRate, 0.25), 4.0)
        let position = track.position.isFinite ? min(max(track.position, 0), track.duration) : 0
        let startSeconds = now.timeIntervalSince1970 - position / rate
        let endSeconds = startSeconds + track.duration / rate
        let startMs = (startSeconds * 1000).rounded()
        let endMs = (endSeconds * 1000).rounded()
        let minBound = Double(Int64.min / 2)
        let maxBound = Double(Int64.max / 2)
        guard startMs.isFinite, endMs.isFinite,
              startMs >= minBound, startMs <= maxBound,
              endMs >= minBound, endMs <= maxBound
        else { return nil }
        return (Int64(startMs), Int64(endMs))
    }
}

extension DiscordActivity {
    struct WirePayload: Encodable, Sendable {
        struct Timestamps: Encodable, Sendable {
            let start: Int64
            let end: Int64
        }

        struct Assets: Encodable, Sendable {
            let largeImage: String?
            let largeText: String?

            private enum CodingKeys: String, CodingKey {
                case largeImage = "large_image"
                case largeText = "large_text"
            }
        }

        struct Metadata: Encodable, Sendable {
            let buttonURLs: [String]

            private enum CodingKeys: String, CodingKey {
                case buttonURLs = "button_urls"
            }
        }

        let applicationID: String
        let name: String
        let type: Int
        let createdAt: Int64
        let statusDisplayType: Int
        let details: String
        let detailsURL: String?
        let state: String?
        let timestamps: Timestamps?
        let assets: Assets?
        let buttons: [String]?
        let metadata: Metadata?

        private enum CodingKeys: String, CodingKey {
            case applicationID = "application_id"
            case name
            case type
            case createdAt = "created_at"
            case statusDisplayType = "status_display_type"
            case details
            case detailsURL = "details_url"
            case state
            case timestamps
            case assets
            case buttons
            case metadata
        }
    }

    var wirePayload: WirePayload {
        let timestamps: WirePayload.Timestamps? = if let startTimestamp, let endTimestamp {
            WirePayload.Timestamps(start: startTimestamp, end: endTimestamp)
        } else {
            nil
        }
        // Only emit assets with an image so Discord never sees an imageless assets object
        let assets: WirePayload.Assets? = if let largeImage {
            WirePayload.Assets(largeImage: largeImage, largeText: largeText)
        } else {
            nil
        }
        let hasButtons = !buttons.isEmpty && buttons.count == buttonURLs.count
        return WirePayload(
            applicationID: applicationID,
            name: name,
            type: type,
            createdAt: createdAt,
            statusDisplayType: statusDisplayType,
            details: details,
            detailsURL: detailsURL,
            state: state,
            timestamps: timestamps,
            assets: assets,
            buttons: hasButtons ? buttons : nil,
            metadata: hasButtons ? WirePayload.Metadata(buttonURLs: buttonURLs) : nil
        )
    }
}
