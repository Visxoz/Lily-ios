import Foundation

extension YTMusic {
    /// Lyrics found while a site was on hold are incomplete, not worth keeping
    public func lyricsHeld(since start: ContinuousClock.Instant) -> Bool {
        ([LyricsHub.host, LrcRed.host, LRCLIB.host] + KuGou.hosts).contains { ThirdParty.shared.isHeld($0, at: start) }
    }

    /// YouTube's lyrics, or another site's better ones that agree with them. Nil when there are none.
    /// Only YouTube's failure throws, so the song is asked again rather than shown unchecked.
    @concurrent
    public func lyrics(for song: Track, excluding wrong: Set<LyricsSource> = []) async throws -> Lyrics? {
        // A music video's timing is its own, which other sites' songs needn't share.
        guard !song.isVideo else { return try await wrong.contains(.youtube) ? nil : youtubeLyrics(videoId: song.id) }
        let (track, next) = try await withLength(song)
        async let sites = Self.otherSites(for: track, excluding: wrong)
        // Asked even when reported wrong as only its failure shows the network is down, then neither shown nor checked against
        let youtube = try await youtubeLyrics(videoId: track.id, next: next)
        let own = wrong.contains(.youtube) ? nil : youtube
        let found = await sites
        var apple = found.apple.compactMap { Lyrics.checked($0, against: own) }
        var others = found.others.compactMap { Lyrics.checked($0, against: own) }
        let agreed = apple + others
        // KuGou is slow and often has another version, so it's asked only for word timing the rest lack, where
        // YouTube's lyrics can vouch for it. The hub's KuGou lyrics are timed by the line alone.
        let wantsWords = own != nil && !agreed.contains(where: \.isWordSynced)
        // LRCLIB only for timing YouTube's lyrics lack, unless the hub asked it already.
        let wantsLines = own?.isSynced != true && !found.answered.contains("lrclib") && !agreed.contains(where: \.isSynced)
        // The hub stops at word timing before checking it, so when that disagreed before lrc.red answered, it's
        // asked here.
        let wantsLrcRed = wantsWords && !found.answered.contains("binimum")
        async let kugou = wantsWords && !wrong.contains(.kugou) ? Self.asked(.kugou, for: track) : nil
        async let lrclib = wantsLines && !wrong.contains(.lrclib) ? Self.asked(.lrclib, for: track) : nil
        async let lrcRed = wantsLrcRed && !wrong.contains(.lrcRed) ? Self.asked(.lrcRed, for: track) : nil
        others += await [kugou, lrclib].compactMap { Lyrics.checked($0, against: own) }
        if let late = Lyrics.checked(await lrcRed, against: own) { apple.append(late) }
        // The other sites fold a cancellation into nil, which mustn't pass for their having none.
        try Task.checkCancellation()
        return Lyrics.chosen(youtube: own, apple: apple, others: others)
    }

    /// Unchecked as chosen by hand, the hub asked only for its own sites so each answers as among the rest
    @concurrent
    public func lyrics(for song: Track, from sources: Set<LyricsSource>) async -> [LyricsSource: Lyrics] {
        let (track, next) = (try? await withLength(song)) ?? (song, nil)
        let fromHub = sources.intersection(LyricsSource.hubOnly)
        async let hub = fromHub.isEmpty ? nil : LyricsHub.lyrics(for: track, awaiting: Set(fromHub.map(\.rawValue)))
        async let own = try? (sources.contains(.youtube) ? self.youtubeLyrics(videoId: track.id, next: next) : nil)
        var found = await withTaskGroup(of: (LyricsSource, Lyrics?).self) { group in
            for source in sources.subtracting(fromHub.union([.youtube])) { group.addTask { (source, await Self.asked(source, for: track)) } }
            return await group.reduce(into: [LyricsSource: Lyrics]()) { $0[$1.0] = $1.1 }
        }
        let byProvider = await hub?.byProvider ?? [:]
        for source in fromHub { found[source] = byProvider[source.rawValue] }
        found[.youtube] = await own
        return found
    }

    /// Held to seconds as the lyrics wait on it, LRCLIB and lrc.red longer as they may search after a miss
    private static func asked(_ source: LyricsSource, for track: Track) async -> Lyrics? {
        switch source {
        case .kugou: await LyricsSite.within(.seconds(4)) { try await KuGou.lyrics(for: track) }
        case .lrclib: await LyricsSite.within(.seconds(7)) { try await LRCLIB.lyrics(for: track) }
        case .lrcRed: await LyricsSite.within(.seconds(6)) { try await LrcRed.lyrics(for: track) }
        case .youtube, .betterLyrics, .spicyLyrics, .qqMusic: nil
        }
    }

    /// Where a song is sung, by YouTube's timed lyrics alone: never the hub, whose pass check a song merely played
    /// shouldn't start. Nil when it has none or they're untimed.
    @concurrent
    public func sung(videoId: String) async throws -> [Range<Double>]? {
        guard let browseId = try await lyricsBrowseId(videoId) else { return nil }
        return try await timedLyrics(browseId)?.sung
    }

    /// Where the song's lyrics are browsed, by YouTube's answer for it, asked unless `fetched`.
    private func lyricsBrowseId(_ videoId: String, next fetched: JSON? = nil) async throws -> String? {
        let next = if let fetched { fetched } else { try await innerTube.next(["videoId": videoId], authenticated: false) }
        return Lyrics.browseId(in: next)
    }

    /// The track with its length, which the other sites need and home tiles lack, and the `next` answer read for it.
    private func withLength(_ track: Track) async throws -> (Track, JSON?) {
        guard track.duration == nil else { return (track, nil) }
        let locale = innerTube.currentLocale()
        let next = try await innerTube.next(["videoId": track.id], authenticated: false, locale: locale)
        var known = track
        known.duration = (try? Renderers.queue(in: next, language: locale.hl))?.first { $0.id == track.id }?.duration
        return (known, next)
    }

    /// The hub's lyrics, and lrc.red's when the hub has no word timing of Apple Music's kind. Neither waits on
    /// YouTube's, so both run alongside them.
    static func otherSites(
        for track: Track, excluding wrong: Set<LyricsSource> = [], hedgingAfter delay: Duration = .seconds(1.5),
        hub: @escaping @Sendable (Track, Set<String>) async -> LyricsHub.Found? = { await LyricsHub.lyrics(for: $0, ignoring: $1) },
        lrcRed: @escaping @Sendable (Track) async -> Lyrics? = { await YTMusic.asked(.lrcRed, for: $0) }
    ) async -> LyricsHub.Found {
        await withTaskGroup(of: OtherSite?.self) { group in
            defer { group.cancelAll() }
            let ignored = Set(wrong.map(\.rawValue))
            group.addTask { .hub(await hub(track, ignored) ?? LyricsHub.Found()) }
            // lrc.red starts early when the hub is slow
            group.addTask {
                try? await Task.sleep(for: delay)
                return Task.isCancelled ? nil : .hubSlow
            }
            var found: LyricsHub.Found?
            // lrc.red reported wrong stands as answered with none
            var lrcRedAnswer: Lyrics?? = wrong.contains(.lrcRed) ? .some(nil) : nil
            var askedLrcRed = lrcRedAnswer != nil
            for await case let site? in group {
                switch site {
                case .hub(var answer):
                    // lrc.red's answer already in is kept past word timing, so it isn't asked again
                    guard asksLrcRedNow(&answer, for: track) || (lrcRedAnswer != nil && !answer.answered.contains("binimum")) else { return answer }
                    found = answer
                case .hubSlow: break
                case .lrcRed(let answer): lrcRedAnswer = answer
                }
                if !askedLrcRed {
                    askedLrcRed = true
                    group.addTask { .lrcRed(await lrcRed(track)) }
                }
                guard var found, let lrcRedAnswer else { continue }
                if let lrcRedAnswer { found.apple.append(lrcRedAnswer) }
                // Its own answer stands for the hub's, so it isn't asked again once YouTube's lyrics are in.
                found.answered.insert("binimum")
                return found
            }
            return found ?? LyricsHub.Found()
        }
    }

    private enum OtherSite: Sendable {
        case hub(LyricsHub.Found)
        case hubSlow
        case lrcRed(Lyrics?)
    }

    /// Keeps binimum, lrc.red, as answered only where it searched as lrc.red would, asks lrc.red now only without
    /// Apple Music word timing
    static func asksLrcRedNow(_ found: inout LyricsHub.Found, for track: Track) -> Bool {
        if found.answered.contains("binimum"), !LrcRed.searchesAsGiven(track) { found.answered.remove("binimum") }
        return !found.answered.contains("binimum") && !found.apple.contains(where: \.isWordSynced)
    }

    /// Timed lines as the Android app is given them, else the web client's block of text. Nil when the song has none.
    /// `fetched` is YouTube's answer for the song when it was already asked.
    private func youtubeLyrics(videoId: String, next fetched: JSON? = nil) async throws -> Lyrics? {
        guard let browseId = try await lyricsBrowseId(videoId, next: fetched) else { return nil }
        do {
            if let timed = try await timedLyrics(browseId) { return timed }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The web client's lyrics follow, which are the same words.
        }
        return try Lyrics(plain: await innerTube.browse(browseId, authenticated: false))
    }

    /// Timed lines as the Android app is given them. Not retried: the lyrics fall back to the web's, and `sung` stays
    /// unknown.
    private func timedLyrics(_ browseId: String) async throws -> Lyrics? {
        Lyrics(timed: try await innerTube.post("browse", body: ["browseId": browseId], client: .androidMusic, authenticated: false, retries: 0))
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

    /// Another site's lyrics where they agree with YouTube's, which are always the recording playing, or where
    /// YouTube has none to hold them to.
    static func checked(_ other: Lyrics?, against own: Lyrics?) -> Lyrics? {
        guard let other, let own else { return other }
        return LyricsMatch.agrees(own, other) ? other : nil
    }

    /// The Lyrics tab's browse ID, which a song without lyrics leaves out.
    static func browseId(in next: JSON) -> String? {
        Renderers.watchNextTabs(next).lazy.compactMap { tab -> String? in
            let endpoint = tab["endpoint"]
            guard Renderers.pageType(endpoint) == "MUSIC_PAGE_TYPE_TRACK_LYRICS" else { return nil }
            return endpoint["browseEndpoint", "browseId"].string
        }.first
    }

    /// Nil when the answer isn't in the shape expected or has no lines. Starts and ends are each kept only if every
    /// line has one, and ends only with starts.
    init?(timed response: JSON) {
        let data = response["contents", "elementRenderer", "newElement", "type", "componentType", "model", "timedLyricsModel", "lyricsData"]
        let timed = data["timedLyricsData"].array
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
