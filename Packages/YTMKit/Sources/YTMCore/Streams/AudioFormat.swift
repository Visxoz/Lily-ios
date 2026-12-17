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
        formats = json["streamingData", "adaptiveFormats"].elements.compactMap(Format.init(json:))
        let audio = json["playerConfig", "audioConfig"]
        loudnessDb = audio["loudnessDb"].double
        loudnessShift = audio["loudnessTargetLkfs"].double.map { $0 + 14 } ?? 0
        sabrAddress = json["streamingData", "serverAbrStreamingUrl"].string
        sabrConfig = json["playerConfig", "mediaCommonConfig", "mediaUstreamerRequestConfig", "videoPlaybackUstreamerConfig"].string
    }

    private static let playabilityMask =
        "playabilityStatus(status,reason,errorScreen.playerErrorMessageRenderer.subreason\(FieldMasks.textPlain))"
    private static let plainFormatFields =
        "itag,url,bitrate,mimeType,contentLength,approxDurationMs,loudnessDb,isDrc,audioChannels,audioTrack(audioIsDefault,id),xtags"
    private static let audioConfigFields = "audioConfig(loudnessDb,loudnessTargetLkfs)"

    /// Loudness alone, without streaming formats
    static let loudnessFieldMask = "playerConfig.\(audioConfigFields)"

    /// Plain client answers, omitting SABR and cipher fields
    static let plainFieldMask =
        "\(playabilityMask),streamingData.adaptiveFormats(\(plainFormatFields)),\(loudnessFieldMask)"

    /// Signed-out web client answers that may serve scrambled URLs or SABR
    static let sabrFieldMask =
        "\(playabilityMask),streamingData(serverAbrStreamingUrl,adaptiveFormats(\(plainFormatFields),signatureCipher,lastModified)),"
        + "playerConfig(\(audioConfigFields),mediaCommonConfig.mediaUstreamerRequestConfig.videoPlaybackUstreamerConfig)"

    /// Signed-in web answers without SABR fields or play-report URLs
    static let premiumFormatMask =
        "\(playabilityMask),streamingData.adaptiveFormats(\(plainFormatFields),signatureCipher),\(loudnessFieldMask)"

    /// Signed-in webRemix answers also carry play-report URLs and the session check, without SABR fields
    static let premiumFieldMask = "\(premiumFormatMask),\(PlayReport.fieldMask)"

    private static let transientReasons = ["try again", "content isn", "content is not", "this app"]
    private static let lastingLoginReasons = ["your age", "age-restricted", "inappropriate", "private"]

    /// English words tell an age gate from the bot check sharing its status,
    /// and try again later or content isn't available mean throttling, or a client YouTube stopped serving
    static func lasting(_ status: String, _ words: String) -> Bool {
        let reason = words.lowercased()
        guard !transientReasons.contains(where: { reason.contains($0) }) else { return false }
        return switch status {
        case "ERROR", "UNPLAYABLE", "AGE_CHECK_REQUIRED", "AGE_VERIFICATION_REQUIRED": true
        case "LOGIN_REQUIRED": lastingLoginReasons.contains { reason.contains($0) }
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
    /// YouTube's default track, which may be an auto-dub rather than the original
    let isDefaultAudio: Bool
    /// The encode's time stamp and tags, which name the format to SABR
    let lastModified: UInt64?
    let xtags: String?
    /// Tagged `acont=original`, which YouTube sometimes leaves off the default when that's an auto-dub
    let isOriginal: Bool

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
        isOriginal = xtags.map(Self.isOriginal) ?? false
    }

    /// A stereo mix the decoders play, not a dynamic-range compressed variant or surround
    var isPlain: Bool {
        !isDrc && channels.map { $0 <= 2 } ?? true
    }

    private static let acontBytes = Array("acont".utf8)
    private static let originalBytes = Array("original".utf8)
    private static let acontOriginalBytes = Array("acont=original".utf8)

    /// As text, or the usual base64url protobuf of repeated `{1: key, 2: value}` pairs
    private static func isOriginal(_ xtags: String) -> Bool {
        guard !xtags.isEmpty else { return false }
        let utf8 = xtags.utf8
        // Base64url tags never contain '=', so skip text scanning for the common wire form
        if utf8.contains(UInt8(ascii: "=")) {
            var start = utf8.startIndex
            while start < utf8.endIndex {
                var end = start
                while end < utf8.endIndex {
                    let byte = utf8[end]
                    if byte == UInt8(ascii: ":") || byte == UInt8(ascii: ",") || byte == UInt8(ascii: ";") || byte == UInt8(ascii: "&") {
                        break
                    }
                    utf8.formIndex(after: &end)
                }
                if utf8[start..<end].elementsEqual(acontOriginalBytes) { return true }
                start = end < utf8.endIndex ? utf8.index(after: end) : end
            }
        }
        guard let data = Data(base64URLEncoded: xtags), let pairs = Protobuf.fields(of: ArraySlice(data)) else { return false }
        return pairs.contains { field in
            guard field.number == 1, case .bytes(let pair) = field.value, let entry = Protobuf.fields(of: pair) else { return false }
            return Protobuf.bytes(1, in: entry)?.elementsEqual(acontBytes) == true
                && Protobuf.bytes(2, in: entry)?.elementsEqual(originalBytes) == true
        }
    }

    /// Opus in WebM, or AAC-LC and HE-AAC in MP4, quotes keeping out `mp4a.40.29`
    private static func codec(mime: String) -> AudioCodec? {
        if mime.hasPrefix("audio/webm"), mime.contains("opus") { return .opus }
        if mime.hasPrefix("audio/mp4"), mime.contains("\"mp4a.40.2\"") || mime.contains("\"mp4a.40.5\"") { return .aac }
        return nil
    }
}

/// Opus before AAC, the best within `maxKbps` or the lowest, scrambled ones counting for the Premium path's 774 and 141
/// The free path takes only a plain URL, `overSABR` any format, `keep` narrows them while the track is picked from all
func bestAudio(_ formats: [Format], maxKbps: Int?, overSABR: Bool = false, keep: (Format) -> Bool = { _ in true }) -> Format? {
    var hasOriginal = false
    for index in formats.indices {
        guard formats[index].codec != nil, formats[index].isPlain, formats[index].isOriginal else { continue }
        if overSABR || formats[index].url != nil || formats[index].signatureCipher != nil {
            hasOriginal = true
            break
        }
    }
    let maxBps = maxKbps.map { $0 * 1000 }
    // Track indices so the loop never copies or retains 120-byte Format structs per element
    var opusWithin: Int?
    var opusLowest: Int?
    var aacWithin: Int?
    var aacLowest: Int?

    @inline(__always)
    func consider(_ index: Int, bitrate: Int, itag: Int, within: inout Int?, lowest: inout Int?) {
        if let maxBps {
            if bitrate <= maxBps {
                if let current = within {
                    if (formats[current].bitrate, formats[current].itag) < (bitrate, itag) { within = index }
                } else {
                    within = index
                }
            }
            if within == nil {
                if let current = lowest {
                    if bitrate < formats[current].bitrate { lowest = index }
                } else {
                    lowest = index
                }
            }
        } else if let current = within {
            if (formats[current].bitrate, formats[current].itag) < (bitrate, itag) { within = index }
        } else {
            within = index
        }
    }

    for index in formats.indices {
        guard let codec = formats[index].codec, formats[index].isPlain,
              hasOriginal ? formats[index].isOriginal : formats[index].isDefaultAudio,
              overSABR || formats[index].url != nil || formats[index].signatureCipher != nil,
              keep(formats[index])
        else { continue }
        let bitrate = formats[index].bitrate
        let itag = formats[index].itag
        switch codec {
        case .opus:
            consider(index, bitrate: bitrate, itag: itag, within: &opusWithin, lowest: &opusLowest)
        case .aac:
            if opusWithin == nil && opusLowest == nil {
                consider(index, bitrate: bitrate, itag: itag, within: &aacWithin, lowest: &aacLowest)
            }
        case .flac, .alac:
            break
        }
    }
    return (opusWithin ?? opusLowest ?? aacWithin ?? aacLowest).map { formats[$0] }
}

/// Format `itag` of the wanted track, for carrying on with the same stream
func sameFormat(_ formats: [Format], itag: Int, usable: (Format) -> Bool) -> Format? {
    let wanted = wantedTrack(formats, usable: usable)
    return formats.first { $0.itag == itag && usable($0) && wanted($0) }
}

/// The original when a usable one's tagged, as YouTube sometimes makes an auto-dub the default, else the default
private func wantedTrack(_ formats: [Format], usable: (Format) -> Bool) -> (Format) -> Bool {
    let original = formats.contains { $0.codec != nil && $0.isPlain && usable($0) && $0.isOriginal }
    return { $0.isPlain && (original ? $0.isOriginal : $0.isDefaultAudio) }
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
