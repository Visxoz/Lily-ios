import Foundation

struct PlayerResponse: Sendable {
    let formats: [Format]
    /// The player-wide loudness, for formats that carry none of their own.
    let loudnessDb: Double?
    /// What moves a loudness to -14 LKFS, the plain clients' target, as the web client measures against -7
    let loudnessShift: Double
    /// SABR's address, `n` still scrambled, and the config its requests repeat, base64url
    let sabrAddress: String?
    let sabrConfig: String?

    /// Fails with YouTube's own reason when it won't play the video.
    init(json: JSON) throws {
        let playability = json["playabilityStatus"]
        guard let status = playability["status"].string else {
            throw YTMError(.parse, String(localized: "YouTube's player sent an answer the app couldn't read."))
        }
        guard status == "OK" else {
            let reason = playability["reason"].string
            // The subreason may name throttling
            let detail = playability["errorScreen", "playerErrorMessageRenderer", "subreason"].text
            let lasting = Self.lasting(status, [reason, detail].compactMap { $0 }.joined(separator: " "))
            throw YTMError(lasting ? .unavailable : .unplayable, reason ?? String(localized: "YouTube won't play this (\(status))."))
        }
        formats = json["streamingData", "adaptiveFormats"].array.compactMap(Format.init(json:))
        let audio = json["playerConfig", "audioConfig"]
        loudnessDb = audio["loudnessDb"].double
        loudnessShift = audio["loudnessTargetLkfs"].double.map { $0 + 14 } ?? 0
        sabrAddress = json["streamingData", "serverAbrStreamingUrl"].string
        sabrConfig = json["playerConfig", "mediaCommonConfig", "mediaUstreamerRequestConfig", "videoPlaybackUstreamerConfig"].string
    }

    private static let playabilityMask =
        "playabilityStatus(status,reason,errorScreen.playerErrorMessageRenderer.subreason\(FieldMasks.textPlain))"
    private static let plainFormatFields =
        "itag,url,bitrate,mimeType,contentLength,approxDurationMs,loudnessDb,isDrc,audioChannels,audioTrack(audioIsDefault,id)"
    private static let audioConfigFields = "audioConfig(loudnessDb,loudnessTargetLkfs)"

    /// Loudness alone, without streaming formats
    static let loudnessFieldMask = "playerConfig.\(audioConfigFields)"

    /// Plain client answers, omitting SABR and cipher fields
    static let plainFieldMask =
        "\(playabilityMask),streamingData.adaptiveFormats(\(plainFormatFields)),\(loudnessFieldMask)"

    /// Signed-out web client answers that may serve scrambled URLs or SABR
    static let sabrFieldMask =
        "\(playabilityMask),streamingData(serverAbrStreamingUrl,adaptiveFormats(\(plainFormatFields),signatureCipher,lastModified,xtags)),"
        + "playerConfig(\(audioConfigFields),mediaCommonConfig.mediaUstreamerRequestConfig.videoPlaybackUstreamerConfig)"

    /// Signed-in web answers without SABR fields or play-report URLs
    static let premiumFormatMask =
        "\(playabilityMask),streamingData.adaptiveFormats(\(plainFormatFields),signatureCipher),\(loudnessFieldMask)"

    /// Signed-in webRemix answers also carry play-report URLs and the session check, without SABR fields
    static let premiumFieldMask = "\(premiumFormatMask),\(PlayReport.fieldMask)"

    /// English words tell an age gate from the bot check sharing its status,
    /// and try again later or content isn't available mean throttling, or a client YouTube stopped serving
    static func lasting(_ status: String, _ words: String) -> Bool {
        let reason = words.lowercased()
        guard !["try again", "content isn", "content is not", "this app"].contains(where: { reason.contains($0) }) else { return false }
        return switch status {
        case "ERROR", "UNPLAYABLE", "AGE_CHECK_REQUIRED", "AGE_VERIFICATION_REQUIRED": true
        case "LOGIN_REQUIRED": ["your age", "age-restricted", "inappropriate", "private"].contains { reason.contains($0) }
        default: false
        }
    }
}

struct Format: Sendable, Hashable {
    let itag: Int
    let url: String?
    /// `s`, `sp` and `url`, when the URL is scrambled and needs the player script to unlock.
    let signatureCipher: String?
    /// In bits per second.
    let bitrate: Int
    /// Nil for audio the engine doesn't decode, such as HE-AAC v2.
    let codec: AudioCodec?
    let contentLength: Int64?
    let durationSeconds: Double?
    let loudnessDb: Double?
    /// A dynamic-range compressed variant, which sounds flattened.
    let isDrc: Bool
    let channels: Int?
    /// False for a dubbed or described track beside the original.
    let isDefaultAudio: Bool
    /// The encode's time stamp and tags, which name the format to SABR
    let lastModified: UInt64?
    let xtags: String?

    init?(json: JSON) {
        guard let itag = json["itag"].int, let mime = json["mimeType"].string, mime.hasPrefix("audio/") else {
            return nil
        }
        self.itag = itag
        url = json["url"].string
        signatureCipher = json["signatureCipher"].string
        bitrate = json["bitrate"].int ?? 0
        codec = Self.codec(mime: mime)
        contentLength = json["contentLength"].string.flatMap { Int64($0) }
        durationSeconds = json["approxDurationMs"].double.map { $0 / 1000 }
        loudnessDb = json["loudnessDb"].double
        isDrc = json["isDrc"].bool ?? false
        channels = json["audioChannels"].int
        let track = json["audioTrack"]
        isDefaultAudio = track.exists ? track["audioIsDefault"].bool ?? false : true
        lastModified = json["lastModified"].string.flatMap { UInt64($0) }
        xtags = json["xtags"].string
    }

    /// The original stereo mix: not a dynamic-range compressed variant, a dubbed track or surround.
    var isPlain: Bool {
        !isDrc && channels.map { $0 <= 2 } ?? true && isDefaultAudio
    }

    /// Opus in WebM, or AAC-LC and HE-AAC in MP4, quotes keeping out `mp4a.40.29`
    private static func codec(mime: String) -> AudioCodec? {
        if mime.hasPrefix("audio/webm"), mime.contains("opus") { return .opus }
        if mime.hasPrefix("audio/mp4"), mime.contains("\"mp4a.40.2\"") || mime.contains("\"mp4a.40.5\"") { return .aac }
        return nil
    }
}

/// Opus before AAC, the best within `maxKbps` or the lowest, scrambled ones counting for the Premium path's 774 and 141
/// The free path takes only a plain URL, and `overSABR` any format, as SABR needs no address of its own
func bestAudio(_ formats: [Format], maxKbps: Int?, overSABR: Bool = false) -> Format? {
    func pick(_ codec: AudioCodec) -> Format? {
        let candidates = formats.filter { format in
            format.codec == codec && (overSABR || format.url != nil || format.signatureCipher != nil) && format.isPlain
        }
        let within = maxKbps.map { kbps in candidates.filter { $0.bitrate <= kbps * 1000 } } ?? candidates
        return within.max { ($0.bitrate, $0.itag) < ($1.bitrate, $1.itag) }
            ?? candidates.min { $0.bitrate < $1.bitrate }
    }
    return pick(.opus) ?? pick(.aac)
}

/// googlevideo checks the User-Agent is that of the client that asked.
func makeStream(_ format: Format, url: URL, userAgent: String, response: PlayerResponse, isPremium: Bool) -> ResolvedStream {
    ResolvedStream(
        url: url,
        headers: ["User-Agent": userAgent],
        itag: format.itag,
        codec: format.codec ?? .aac,
        contentLength: format.contentLength ?? 0,
        bitrate: format.bitrate,
        duration: format.durationSeconds,
        loudnessDb: (format.loudnessDb ?? response.loudnessDb).map { $0 + response.loudnessShift },
        isPremium: isPremium
    )
}
