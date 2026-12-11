import Foundation

public struct DiscordUser: Codable, Equatable, Sendable {
    let id: String
    public let username: String
    let globalName: String?
    let avatar: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case username
        case globalName = "global_name"
        case avatar
    }

    init(id: String, username: String, globalName: String? = nil, avatar: String? = nil) {
        self.id = id
        self.username = username
        self.globalName = globalName
        self.avatar = avatar
    }

    public var displayName: String {
        if let globalName, !globalName.isEmpty { return globalName }
        return username
    }

    public var avatarURL: URL? {
        if let avatar, Self.isSafeSegment(id), Self.isSafeSegment(avatar) {
            return URL(string: "https://cdn.discordapp.com/avatars/\(id)/\(avatar).webp?size=128")
        }
        let index = ((UInt64(id) ?? 0) >> 22) % 6
        return URL(string: "https://cdn.discordapp.com/embed/avatars/\(index).png")
    }

    private static func isSafeSegment(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}

public enum DiscordConnectionState: Equatable, Sendable {
    case signedOut
    case idle
    case connecting
    case connected
    case failed(String)
}

public struct DiscordTrack: Equatable, Sendable {
    let id: String
    let title: String
    let artists: String
    let album: String?
    public let thumbnail: String?
    public let duration: Double
    public let position: Double
    let speed: Double
    public let isPlaying: Bool
    let isBuffering: Bool
    let capturedAt: Date?
    public let isEpisode: Bool
    public let isUpload: Bool
    public let isLocal: Bool

    public init(
        id: String, title: String, artists: String, album: String?, thumbnail: String?,
        duration: Double, position: Double, speed: Double, isPlaying: Bool,
        isBuffering: Bool = false, capturedAt: Date? = nil,
        isEpisode: Bool, isUpload: Bool, isLocal: Bool
    ) {
        self.id = id
        self.title = title
        self.artists = artists
        self.album = album
        self.thumbnail = thumbnail
        self.duration = duration
        self.position = position
        self.speed = speed
        self.isPlaying = isPlaying
        self.isBuffering = isBuffering
        self.capturedAt = capturedAt
        self.isEpisode = isEpisode
        self.isUpload = isUpload
        self.isLocal = isLocal
    }
}

public struct DiscordPreferences: Equatable, Sendable {
    public let enabled: Bool
    let displayStyle: DiscordDisplayStyle
    let showWhenPaused: Bool
    let showButton: Bool
    let hideEpisodes: Bool
    let status: DiscordStatus
    let appName: String

    public init(settings: Settings) {
        enabled = settings.discordEnabled
        displayStyle = settings.discordDisplay
        showWhenPaused = settings.discordShowWhenPaused
        showButton = settings.discordShowButton
        hideEpisodes = settings.discordHideEpisodes
        status = settings.discordStatus
        appName = settings.discordAppName
    }

    public init(
        enabled: Bool = true, displayStyle: DiscordDisplayStyle = .song, showWhenPaused: Bool = false,
        showButton: Bool = true, hideEpisodes: Bool = false, status: DiscordStatus = .online, appName: String = ""
    ) {
        self.enabled = enabled
        self.displayStyle = displayStyle
        self.showWhenPaused = showWhenPaused
        self.showButton = showButton
        self.hideEpisodes = hideEpisodes
        self.status = status
        self.appName = appName
    }
}

public struct DiscordPreview: Equatable, Sendable {
    public let header: String
    public let details: String
    public let state: String?
    public let largeText: String?
    public let buttonLabel: String?
    public let showsTimestamps: Bool
}
