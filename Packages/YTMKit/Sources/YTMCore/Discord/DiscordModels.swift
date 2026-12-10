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
    let name: String
    public let details: String
    public let state: String?
    public let largeText: String?
    public let buttonLabel: String?
    public let showsTimestamps: Bool
}

/// Stable Discord iOS client metadata, kept off the main actor so UserDefaults is never read at launch
struct DiscordFingerprint: Sendable {
    struct Properties: Encodable, Sendable {
        let os: String
        let browser: String
        let device: String
        let systemLocale: String
        let clientVersion: String
        let releaseChannel: String
        let deviceVendorID: String
        let browserUserAgent: String
        let browserVersion: String
        let osVersion: String
        let clientBuildNumber: Int
        let clientLaunchID: String
        let clientAppState: String
        let clientUUID: String

        private enum CodingKeys: String, CodingKey {
            case os
            case browser
            case device
            case systemLocale = "system_locale"
            case clientVersion = "client_version"
            case releaseChannel = "release_channel"
            case deviceVendorID = "device_vendor_id"
            case browserUserAgent = "browser_user_agent"
            case browserVersion = "browser_version"
            case osVersion = "os_version"
            case clientBuildNumber = "client_build_number"
            case clientLaunchID = "client_launch_id"
            case clientAppState = "client_app_state"
            case clientUUID = "client_uuid"
        }
    }

    private static let vendorIDKey = "lily.discord.deviceVendorID"
    private static let clientUUIDKey = "lily.discord.clientUUID"
    private static let buildNumber = 314013

    static let userAgent = "Discord-iOS/314013;RNA"
    /// Initialised lazily on first off-main Discord call
    static let current = load()

    let properties: Properties
    let superPropertiesBase64: String

    static func load(defaults: UserDefaults = .standard) -> DiscordFingerprint {
        let vendorID = persistedUUID(forKey: vendorIDKey, in: defaults)
        let clientUUID = persistedUUID(forKey: clientUUIDKey, in: defaults)
        let launchID = UUID().uuidString.lowercased()
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        let locale = Locale.current.identifier(.bcp47)
        let properties = Properties(
            os: "iOS",
            browser: "Discord iOS",
            device: "iPhone",
            systemLocale: locale.isEmpty ? "en-US" : locale,
            clientVersion: "314.0",
            releaseChannel: "release",
            deviceVendorID: vendorID,
            browserUserAgent: "",
            browserVersion: "",
            osVersion: osVersion,
            clientBuildNumber: buildNumber,
            clientLaunchID: launchID,
            clientAppState: "active",
            clientUUID: clientUUID
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let base64 = (try? encoder.encode(properties).base64EncodedString()) ?? ""
        return DiscordFingerprint(properties: properties, superPropertiesBase64: base64)
    }

    private static func persistedUUID(forKey key: String, in defaults: UserDefaults) -> String {
        if let existing = defaults.string(forKey: key), !existing.isEmpty { return existing }
        let created = UUID().uuidString.uppercased()
        defaults.set(created, forKey: key)
        return created
    }
}
