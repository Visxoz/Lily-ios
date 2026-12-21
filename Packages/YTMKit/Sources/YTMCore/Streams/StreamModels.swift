import Foundation

/// Low and Normal cap the bitrate for metered connections, High takes the best YouTube offers, 256 kbps Opus with
/// Premium
public enum AudioQuality: String, Codable, CaseIterable, Hashable, Sendable {
    case low, normal, high

    /// Nil for the best there is. YouTube's Opus streams come at about 50, 70 and 130 kbps.
    public var maxKbps: Int? {
        switch self {
        case .low: 64
        case .normal: 192
        case .high: nil
        }
    }
}

public enum AudioCodec: String, Codable, Hashable, Sendable {
    /// In WebM, 48 kHz.
    case opus
    /// AAC-LC or HE-AAC in fragmented MP4, or in the user's own plain file
    case aac
    /// The user's own file
    case flac, alac
}

/// A copy kept of a stream plays online with no request when it was asked as well as the song is now
public struct StreamAsk: Codable, Hashable, Sendable {
    public var quality: AudioQuality
    /// The Premium path answered, so it has nothing better to give
    public var premiumPath: Bool

    public init(quality: AudioQuality, premiumPath: Bool) {
        self.quality = quality
        self.premiumPath = premiumPath
    }

    /// At `quality` or better, no cap being best, and through the Premium path should that be wanted
    public func serves(_ quality: AudioQuality, premiumPath wanted: Bool) -> Bool {
        (self.quality.maxKbps ?? .max) >= (quality.maxKbps ?? .max) && (premiumPath || !wanted)
    }
}

/// What every SABR request for one format repeats
public struct SABRDetails: Codable, Hashable, Sendable {
    let videoId: String
    public let lastModified: UInt64
    let xtags: String?
    /// The player answer's `videoPlaybackUstreamerConfig`, decoded
    let config: Data
    let durationMs: Int64
}

public struct ResolvedStream: Codable, Hashable, Sendable {
    public var url: URL
    /// Headers the download must send, as the client that asked.
    public var headers: [String: String]
    public var itag: Int
    public var codec: AudioCodec
    public var contentLength: Int64
    public var bitrate: Int
    public var duration: Double?
    /// YouTube's loudness measure in dB against -14 LKFS, for normalising.
    public var loudnessDb: Double?
    /// A Premium format (774 or 141). Free formats the web client gives a Premium account are not.
    public var isPremium: Bool
    /// The plain-URL client it came from, if one, so a refresh it refuses too can ask it last.
    public var client: String?
    /// The web client the Premium path got it from, kept apart from `client` as refreshes and cut-offs key on that
    public var webClient: String?
    /// What it was resolved to play as, nil for an upload or a copy kept before this was recorded
    public var asked: StreamAsk?
    /// Set when `url` is SABR's, which streams the file by request rather than by range, nil once kept
    public var sabr: SABRDetails?
    /// True, or nil for a copy kept before every loudness was moved to -14 LKFS
    public var levelled: Bool? = true
    /// A lossless copy's first bytes as Monochrome's file was checked, which the engine holds it to
    public var losslessHead: Data?
    /// When a lossless copy's signed link runs out, if Monochrome said
    public var losslessExpiry: Date?

    /// An older copy without a client came by the web client, which measures against -7 LKFS
    public var levelledLoudnessDb: Double? {
        levelled == nil && client == nil ? loudnessDb.map { $0 + Self.webLoudnessShift } : loudnessDb
    }

    private static let webLoudnessShift = 7.0

    /// Came by a client asked after the token path, below the quality the others give
    public var isLesser: Bool { ClientProfile.lesserStreamClients.contains { $0.name == client } }

    public init(
        url: URL, headers: [String: String], itag: Int, codec: AudioCodec,
        contentLength: Int64, bitrate: Int, duration: Double?, loudnessDb: Double?,
        isPremium: Bool = false
    ) {
        self.url = url
        self.headers = headers
        self.itag = itag
        self.codec = codec
        self.contentLength = contentLength
        self.bitrate = bitrate
        self.duration = duration
        self.loudnessDb = loudnessDb
        self.isPremium = isPremium
    }

    /// "OPUS 165", with Premium formats at YouTube's nominal 256 kbps.
    public var badge: String {
        let kbps = PremiumResolver.premiumItags.contains(itag) ? 256 : (bitrate + 500) / 1000
        return "\(codec.rawValue.uppercased()) \(kbps)"
    }
}
