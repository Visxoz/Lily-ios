import Foundation

/// The little of Apple's HLS playlists a moving cover needs: a master's variants, and the one file each variant's
/// segments are byte ranges of, which is the whole clip.
enum HLSPlaylist {
    struct Variant: Sendable {
        let uri: String
        /// Average bitrate when declared, falling back to peak bandwidth, which matches actual file size
        let bandwidth: Int
        let width: Int
        let height: Int
        let frameRate: Double?
        let isHEVC: Bool
        let hasAudio: Bool
        let isHDR: Bool

        var pixels: Int { width * height }
        var longEdge: Int { max(width, height) }
        var isHighFPS: Bool { (frameRate ?? 0) > 35 }

        /// HEVC above pixel count so a compact HEVC stream always beats a bloated AVC one, then video-only, SDR,
        /// resolution and smaller bitrate
        var rank: (Int, Int, Int, Int, Int) {
            (isHEVC ? 1 : 0, hasAudio ? 0 : 1, isHDR ? 0 : 1, pixels, -bandwidth)
        }

        fileprivate var fallbackOrder: (Int, Int, Int, Int) {
            (bandwidth, isHEVC ? 0 : 1, hasAudio ? 1 : 0, isHDR ? 1 : 0)
        }
    }

    struct MediaFile: Equatable, Sendable {
        let url: URL
        /// Exclusive end byte of the highest referenced range, nil when any segment is unranged
        let byteEnd: Int64?
    }

    /// Bandwidth and long-edge caps per shape and network so moving covers stay crisp without multi-megabyte waste
    static func caps(shape: MotionShape, cellular: Bool) -> (bandwidth: Int, maxEdge: Int) {
        if cellular { return (900_000, 720) }
        switch shape {
        case .square: return (1_200_000, 720)
        case .tall: return (1_500_000, 960)
        }
    }

    /// The variant to download, resolved against the master's URL: prefers HEVC SDR video-only <= 35 fps within the
    /// shape and network caps, widening step-by-step and falling back to the lowest-bandwidth variant overall
    static func variant(inMaster text: String, at url: URL, shape: MotionShape = .tall, cellular: Bool = false) -> URL? {
        let all = variants(in: text)
        guard !all.isEmpty else { return nil }
        // Prefer variants with a video resolution so unlabelled audio streams never win cellular fallback
        let sized = all.filter { $0.width > 0 && $0.height > 0 }
        let pool = sized.isEmpty ? all : sized
        let cap = caps(shape: shape, cellular: cellular)
        let underCap = pool.filter { $0.bandwidth <= cap.bandwidth }
        let inBounds = underCap.filter { $0.longEdge <= cap.maxEdge }
        let isPreferred: (Variant) -> Bool = { !$0.isHDR && !$0.hasAudio && !$0.isHighFPS }
        let tiers: [[Variant]] = [
            inBounds.filter(isPreferred),
            inBounds,
            underCap.filter(isPreferred),
            underCap,
        ]
        let pick = tiers.first(where: { !$0.isEmpty })?.max { $0.rank < $1.rank }
            ?? pool.min { $0.fallbackOrder < $1.fallbackOrder }
        return pick.flatMap { URL(string: $0.uri, relativeTo: url)?.absoluteURL }
    }

    static func variants(in text: String) -> [Variant] {
        var variants: [Variant] = []
        var pending: [Substring: Substring]?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = trimmed(rawLine)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = attributes(line.dropFirst("#EXT-X-STREAM-INF:".count))
            } else if !line.hasPrefix("#"), let stream = pending {
                pending = nil
                // Narrow types so a hostile playlist's numbers can't overflow the product or the rank's negation
                guard let peak = stream["BANDWIDTH"].flatMap({ UInt32($0) }), peak > 0 else { continue }
                let average = stream["AVERAGE-BANDWIDTH"].flatMap { UInt32($0) }.flatMap { $0 > 0 ? $0 : nil }
                let effective = average ?? peak
                let size = stream["RESOLUTION"]?.split(separator: "x").compactMap { UInt16($0) } ?? []
                let width = size.count == 2 ? Int(size[0]) : 0
                let height = size.count == 2 ? Int(size[1]) : 0
                let codecs = (stream["CODECS"] ?? "").split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces).lowercased()
                }.filter { !$0.isEmpty }
                let isHEVC = codecs.contains { $0.hasPrefix("hvc1") || $0.hasPrefix("hev1") }
                let hasAudio = codecs.contains(where: isAudioCodec)
                // Audio-only streams carry no video for moving artwork
                let isAudioOnly = width == 0 && height == 0 && !codecs.isEmpty && codecs.allSatisfy(isAudioCodec)
                guard !isAudioOnly else { continue }
                let videoRange = stream["VIDEO-RANGE"]?.uppercased()
                let isHDR = videoRange == "PQ" || videoRange == "HLG"
                let frameRate = stream["FRAME-RATE"].flatMap { Double($0) }.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                variants.append(Variant(
                    uri: String(line),
                    bandwidth: Int(effective),
                    width: width,
                    height: height,
                    frameRate: frameRate,
                    isHEVC: isHEVC,
                    hasAudio: hasAudio,
                    isHDR: isHDR
                ))
            }
        }
        return variants
    }

    /// The file the map and every segment name, resolved against the variant's URL, plus the exclusive end byte when
    /// every map and segment carries a valid byte range, nil when segments name several files
    static func mediaFile(inVariant text: String, at url: URL) -> MediaFile? {
        var files = Set<Substring>()
        var pendingRange: Substring?
        var previousSegmentEnd: Int64?
        var maxEnd: Int64 = 0
        var allRanged = true
        var segmentCount = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = trimmed(rawLine)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXT-X-MAP:") {
                let map = attributes(line.dropFirst("#EXT-X-MAP:".count))
                guard let uri = map["URI"] else { return nil }
                files.insert(uri)
                if let range = map["BYTERANGE"], let end = byteRangeEnd(range, defaultOffset: 0) {
                    maxEnd = max(maxEnd, end)
                } else {
                    allRanged = false
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = line.dropFirst("#EXT-X-BYTERANGE:".count)
            } else if !line.hasPrefix("#") {
                files.insert(line)
                segmentCount += 1
                if let range = pendingRange, let end = byteRangeEnd(range, defaultOffset: previousSegmentEnd) {
                    previousSegmentEnd = end
                    maxEnd = max(maxEnd, end)
                } else {
                    allRanged = false
                    previousSegmentEnd = nil
                }
                pendingRange = nil
            }
        }
        guard files.count == 1, let file = files.first,
              let resolved = URL(string: String(file), relativeTo: url)?.absoluteURL
        else { return nil }
        return MediaFile(url: resolved, byteEnd: segmentCount > 0 && allRanged && maxEnd > 0 ? maxEnd : nil)
    }

    /// Parses `<length>[@<offset>]`, returning the exclusive end byte `offset + length`, or nil if malformed
    private static func byteRangeEnd(_ value: Substring, defaultOffset: Int64?) -> Int64? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let length = Int64(parts[0]), length > 0 else { return nil }
        let offset: Int64
        if parts.count == 2 {
            guard let parsed = Int64(parts[1]), parsed >= 0 else { return nil }
            offset = parsed
        } else if let defaultOffset, defaultOffset >= 0 {
            offset = defaultOffset
        } else {
            return nil
        }
        let (end, overflow) = offset.addingReportingOverflow(length)
        return overflow ? nil : end
    }

    /// `KEY=value,KEY="quoted, value"`, split only at commas outside quotes, the quotes dropped.
    static func attributes(_ list: Substring) -> [Substring: Substring] {
        var quoted = false
        let pairs = list.split { character in
            if character == "\"" { quoted.toggle() }
            return character == "," && !quoted
        }
        var found: [Substring: Substring] = [:]
        for pair in pairs {
            guard let equals = pair.firstIndex(of: "=") else { continue }
            let key = trimmed(pair[..<equals])
            guard !key.isEmpty else { continue }
            let value = trimmed(pair[pair.index(after: equals)...])
            let wrapped = value.count >= 2 && value.first == "\"" && value.last == "\""
            found[key] = wrapped ? value.dropFirst().dropLast() : value
        }
        return found
    }

    private static func isAudioCodec(_ codec: String) -> Bool {
        codec.hasPrefix("mp4a") || codec.hasPrefix("ec-3") || codec.hasPrefix("ac-3")
            || codec.hasPrefix("opus") || codec.hasPrefix("alac") || codec.hasPrefix("flac")
    }

    private static func trimmed(_ slice: Substring) -> Substring {
        var value = slice
        while value.first?.isWhitespace == true { value = value.dropFirst() }
        while value.last?.isWhitespace == true { value = value.dropLast() }
        return value
    }
}
