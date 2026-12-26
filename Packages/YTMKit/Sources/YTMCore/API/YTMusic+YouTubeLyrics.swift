import Foundation

extension YTMusic {
    /// The video's captions, only once nothing else has the song, a failure is none, but a cancellation isn't
    func captions(videoId: String, excluding wrong: Set<LyricsSource>) async throws -> Lyrics? {
        guard !wrong.contains(.captions) else { return nil }
        let found = await youtubeCaptions(videoId: videoId)
        try Task.checkCancellation()
        return found
    }

    /// One trimmed `player` call for the track list, then the chosen track, visionOS gets them without a PO token.
    /// Held to seconds like the other sites, as the panel waits on it
    func youtubeCaptions(videoId: String) async -> Lyrics? {
        let languages = Locale.preferredLanguages
        return await youtubeCaptions(videoId: videoId, language: languages.joined(separator: ",")) {
            let player = try await self.innerTube.post(
                "player", body: ["videoId": videoId, "contentCheckOk": true, "racyCheckOk": true], client: .visionOS,
                authenticated: false, retries: 0, fieldMask: FieldMasks.captionTracks
            )
            guard let url = Captions.track(in: player, languages: languages) else { return nil }
            guard let data = try await HTTP.body(of: Self.captionRequest(for: url), limit: 8 << 20) else { return nil }
            return Captions.lyrics(data)
        }
    }

    static func captionRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.assumesHTTP3Capable = true
        return request
    }

    func youtubeCaptions(
        videoId: String, language: String, fetch: @escaping @Sendable () async throws -> Lyrics?
    ) async -> Lyrics? {
        let key = "\(videoId)|\(language)"
        return try? await apiCache.captions.value(for: key, keep: { $0.map(DirectLyrics.fits) ?? true }) {
            switch await LyricsSite.withinResult(.seconds(6), fetch) {
            case .answered(let lyrics):
                return lyrics
            case .failed:
                throw YTMError.unreadable
            }
        }
    }

    enum AndroidLyricsOutcome: Equatable, Sendable {
        case resolved(Lyrics?)
        case unresolved
    }

    /// Timed lines as the Android app is given them, else plain lyrics from the same answer before falling back to web
    func youtubeLyrics(videoId: String) async throws -> Lyrics? {
        guard let browseId = try await lyricsBrowseId(videoId) else { return nil }
        return try await fetchYouTubeLyrics(
            browseId: browseId,
            android: { try await self.androidLyrics($0) },
            web: { [apiCache, innerTube] id in
                try await apiCache.plainLyrics.value(for: id) {
                    try Lyrics(plain: await innerTube.browse(id, authenticated: false, fieldMask: FieldMasks.plainLyrics))
                }
            }
        )
    }

    func fetchYouTubeLyrics(
        browseId: String,
        android: (String) async throws -> AndroidLyricsOutcome,
        web: (String) async throws -> Lyrics?
    ) async throws -> Lyrics? {
        let cache = apiCache
        var androidFailed = false
        do {
            if case .resolved(let lyrics) = try await android(browseId) { return lyrics }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The web client's lyrics follow, which are the same words, without poisoning the timed cache
            androidFailed = true
        }
        let plain = try await web(browseId)
        if !androidFailed {
            cache.storeTimedLyrics(plain, for: browseId)
        }
        return plain
    }

    /// Fetches `ANDROID_MUSIC /browse`, resolving timed, plain or "not available" in one round trip and caching for reuse
    func androidLyrics(_ browseId: String) async throws -> AndroidLyricsOutcome {
        let cache = apiCache
        if let cached = cache.timedLyrics(for: browseId) {
            return .resolved(cached)
        }
        return try await cache.coalesceAndroidLyrics(for: browseId) {
            let response = try await self.innerTube.post(
                "browse", body: ["browseId": browseId], client: .androidMusic,
                authenticated: false, needsVisitorData: false, retries: 0, fieldMask: FieldMasks.timedLyrics
            )
            return Self.parseAndroidLyrics(response)
        }
    }

    static func parseAndroidLyrics(_ response: JSON) -> AndroidLyricsOutcome {
        if let timed = Lyrics(timed: response) { return .resolved(timed) }
        do {
            return .resolved(try Lyrics(plain: response))
        } catch {
            return .unresolved
        }
    }
}

extension Lyrics {
    /// Word timing, Apple Music's kind first; then timed lines, Apple Music's kind, YouTube's, then the others';
    /// then YouTube's text, or any. The other sites' have passed `checked`, and come best first.
    static func chosen(youtube own: Lyrics?, apple: [Lyrics], others: [Lyrics]) -> Lyrics? {
        let timed = (apple + others).first(where: \.isWordSynced)
            ?? (apple + [own].compactMap(\.self) + others).first(where: \.isSynced)
        return timed ?? own ?? others.first ?? apple.first
    }

    /// Split YouTube's words just once across both rounds, and only if another site has lyrics to check
    static func checking(against own: Lyrics?) -> (Lyrics?) -> Lyrics? {
        lazy var reference = own.map(LyricsMatch.prepare)
        return { other in
            guard let other, let reference else { return other }
            return LyricsMatch.agrees(reference, other) ? other : nil
        }
    }

    /// Nil when the answer isn't in the shape expected or has no lines. Starts and ends are each kept only if every
    /// line has one, and ends only with starts.
    init?(timed response: JSON) {
        let data = response["contents", "elementRenderer", "newElement", "type", "componentType", "model", "timedLyricsModel", "lyricsData"]
        let timed = data["timedLyricsData"].elements
        guard !timed.isEmpty else { return nil }
        var lines: [String] = []
        var starts: [Double] = []
        var ends: [Double] = []
        lines.reserveCapacity(timed.count)
        starts.reserveCapacity(timed.count)
        ends.reserveCapacity(timed.count)
        for line in timed {
            guard let text = line["lyricLine"].string else { return nil }
            lines.append(text)
            let cue = line["cueRange"]
            if let ms = cue["startTimeMilliseconds"].string.flatMap({ UInt64($0) }) { starts.append(Double(ms) / 1000) }
            if let ms = cue["endTimeMilliseconds"].string.flatMap({ UInt64($0) }) { ends.append(Double(ms) / 1000) }
        }
        let synced = starts.count == lines.count
        self.init(
            lines: lines, starts: synced ? starts : [], ends: synced && ends.count == lines.count ? ends : [],
            source: data["sourceMessage"].string ?? ""
        )
    }

    /// Nil when YouTube answers with a message, such as "Lyrics not available", instead.
    init?(plain response: JSON) throws {
        let contents = response["contents"]
        if contents["messageRenderer"].exists { return nil }
        guard let shelf = contents["sectionListRenderer", "contents"].array.lazy
            .map({ $0["musicDescriptionShelfRenderer"] }).first(where: \.exists),
            let body = shelf["description"].text
        else { throw YTMError(.parse, String(localized: "YouTube's lyrics couldn't be read.")) }
        self.init(lines: Self.lines(body), source: shelf["footer"].text ?? "")
    }

    /// Keeps the blank lines between verses; `\r\n` is one break, and a final break ends the last line rather than
    /// starting an empty one.
    static func lines(_ body: String) -> [String] {
        var lines = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }
}
