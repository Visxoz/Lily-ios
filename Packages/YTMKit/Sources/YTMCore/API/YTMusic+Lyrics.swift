import Foundation

extension YTMusic {
    /// Lyrics found while a site was on hold are incomplete, not worth keeping
    public func lyricsHeld(since start: ContinuousClock.Instant) -> Bool {
        ([LyricsHub.host, LrcRed.host, LRCLIB.host] + KuGou.hosts).contains { ThirdParty.shared.isHeld($0, at: start) }
    }

    /// YouTube's lyrics, or another site's better ones that agree with them, nil when there are none
    /// When `wordsPreferred` is false, skips word-sync upgrades once synced lines are in hand
    @concurrent
    package func lyrics(
        for track: Track, excluding wrong: Set<LyricsSource> = [], wordsPreferred: Bool = true
    ) async throws -> Lyrics? {
        // A music video's timing is its own, which other sites' songs needn't share.
        guard !track.isVideo else { return try await wrong.contains(.youtube) ? nil : youtubeLyrics(videoId: track.id) }
        let (track, next) = try await withLength(track)
        async let sites = Self.otherSites(for: track, excluding: wrong, wordsPreferred: wordsPreferred)
        // Asked even when reported wrong as only its failure shows the network is down, then neither shown nor checked against
        let youtube = try await youtubeLyrics(videoId: track.id, next: next)
        let own = wrong.contains(.youtube) ? nil : youtube
        let found = await sites
        var apple = found.apple.compactMap { Lyrics.checked($0, against: own) }
        var others = found.others.compactMap { Lyrics.checked($0, against: own) }
        let plan = Self.waveTwoPlan(own: own, agreed: apple + others, answered: found.answered, wordsPreferred: wordsPreferred)
        async let kugou = plan.kugou && !wrong.contains(.kugou) ? Self.asked(.kugou, for: track) : nil
        async let lrclib = plan.lrclib && !wrong.contains(.lrclib) ? Self.asked(.lrclib, for: track) : nil
        async let lrcRed = plan.lrcRed && !wrong.contains(.lrcRed) ? Self.asked(.lrcRed, for: track) : nil
        others += await [kugou, lrclib].compactMap { Lyrics.checked($0, against: own) }
        if let late = Lyrics.checked(await lrcRed, against: own) { apple.append(late) }
        // The other sites fold a cancellation into nil, which mustn't pass for their having none.
        try Task.checkCancellation()
        return Lyrics.chosen(youtube: own, apple: apple, others: others)
    }

    struct WaveTwoPlan: Equatable, Sendable {
        let kugou: Bool
        let lrclib: Bool
        let lrcRed: Bool
    }

    static func waveTwoPlan(own: Lyrics?, agreed: [Lyrics], answered: Set<String>, wordsPreferred: Bool) -> WaveTwoPlan {
        let hasSynced = own?.isSynced == true || agreed.contains(where: \.isSynced)
        // KuGou is slow and often has another version, so it's asked only for word timing the rest lack
        let wantsWords = wordsPreferred && own != nil && !agreed.contains(where: \.isWordSynced)
        // LRCLIB only for timing YouTube's lyrics lack, unless the hub asked it already
        let wantsLines = !hasSynced && !answered.contains("lrclib")
        // The hub stops at word timing before checking it, so lrc.red runs here when word timing or synced lines are still needed
        let wantsLrcRed = (wantsWords || (!wordsPreferred && !hasSynced)) && !answered.contains("binimum")
        return WaveTwoPlan(kugou: wantsWords, lrclib: wantsLines, lrcRed: wantsLrcRed)
    }

    /// Unchecked as chosen by hand, reusing hub events for lrc.red and LRCLIB while fetching KuGou KRC directly
    @concurrent
    package func lyrics(for song: Track, from sources: Set<LyricsSource>) async -> [LyricsSource: Lyrics] {
        await lyrics(for: song, from: sources, existing: nil)
    }

    @concurrent
    private func lyrics(for song: Track, from sources: Set<LyricsSource>, existing: Lyrics?) async -> [LyricsSource: Lyrics] {
        var found: [LyricsSource: Lyrics] = [:]
        var needed = sources
        if let existing, let source = LyricsSource(of: existing), needed.contains(source) {
            found[source] = existing
            needed.remove(source)
        }
        guard !needed.isEmpty else { return found }
        let (track, next) = needed == [.youtube] ? (song, nil) : ((try? await withLength(song)) ?? (song, nil))
        let fetched = await Self.fetchSources(
            for: track,
            needed: needed,
            hub: { await LyricsHub.lyrics(for: $0, awaiting: $1) },
            direct: { await Self.asked($0, for: $1) },
            youtube: { try? await self.youtubeLyrics(videoId: track.id, next: next) }
        )
        return found.merging(fetched) { _, new in new }
    }

    static func fetchSources(
        for track: Track,
        needed: Set<LyricsSource>,
        hub: @escaping @Sendable (Track, Set<String>) async -> LyricsHub.Found?,
        direct: @escaping @Sendable (LyricsSource, Track) async -> Lyrics?,
        youtube: @escaping @Sendable () async -> Lyrics?
    ) async -> [LyricsSource: Lyrics] {
        var found: [LyricsSource: Lyrics] = [:]
        let fromHub = needed.intersection(LyricsSource.hubOnly)
        // Hub KuGou is line-synced LRC, so keep it out of hub reuse and fetch word-synced KRC directly alongside
        let hubReused = needed.subtracting([.youtube, .kugou])
        let hubAwaited = needed.subtracting([.youtube])
        async let hubTask = fromHub.isEmpty ? nil : hub(track, Set(hubAwaited.map(\.rawValue)))
        async let kugouTask = needed.contains(.kugou) ? direct(.kugou, track) : nil
        async let ownTask = needed.contains(.youtube) ? youtube() : nil
        let hubResult = await hubTask
        if let hubResult {
            for source in hubReused {
                if let lyrics = hubResult.byProvider[source.rawValue] { found[source] = lyrics }
            }
        }
        let directSources = missingDirectSources(requested: needed.subtracting([.kugou]), found: found, hub: hubResult, for: track)
        if !directSources.isEmpty {
            let directResults = await withTaskGroup(of: (LyricsSource, Lyrics?).self) { group in
                for source in directSources { group.addTask { (source, await direct(source, track)) } }
                return await group.reduce(into: [LyricsSource: Lyrics]()) { $0[$1.0] = $1.1 }
            }
            for (source, lyrics) in directResults { found[source] = lyrics }
        }
        let directKugou = await kugouTask
        if let kugou = directKugou ?? (needed.contains(.kugou) ? hubResult?.byProvider[LyricsSource.kugou.rawValue] : nil) {
            found[.kugou] = kugou
        }
        if let own = await ownTask { found[.youtube] = own }
        return found
    }

    /// Every source's lyrics for the source picker, reusing `existing` when already loaded
    @concurrent
    public func lyricsSources(for song: Track, existing: Lyrics? = nil) async -> [LyricsSource: Lyrics] {
        await lyrics(for: song, from: Set(LyricsSource.allCases), existing: existing)
    }

    /// Direct sites still worth querying after keeping `existing` and whatever the hub already streamed
    static func missingDirectSources(
        requested: Set<LyricsSource>, found: [LyricsSource: Lyrics], hub: LyricsHub.Found?, for track: Track
    ) -> Set<LyricsSource> {
        let directable = requested.subtracting(LyricsSource.hubOnly.union([.youtube]))
        let answered = hub?.answered ?? []
        return directable.filter { source in
            guard found[source] == nil else { return false }
            return switch source {
            case .kugou: true
            case .lrcRed: !LrcRed.searchesAsGiven(track) || !answered.contains(source.rawValue)
            case .lrclib: !LRCLIB.searchesAsGiven(track) || !answered.contains(source.rawValue)
            case .youtube, .betterLyrics, .spicyLyrics, .qqMusic: false
            }
        }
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
        guard case .resolved(let lyrics) = try await androidLyrics(browseId) else { return nil }
        return lyrics?.sung
    }

    /// Where the song's lyrics are browsed, from cache, an already-fetched `next` answer, or a minimal `/next` call
    func lyricsBrowseId(_ videoId: String, next fetched: JSON? = nil) async throws -> String? {
        if let fetched {
            let browseId = Lyrics.browseId(in: fetched)
            if !Renderers.watchNextTabs(fetched).isEmpty {
                apiCache.storeLyricsBrowseId(browseId, for: videoId)
            }
            return browseId
        }
        if let cached = apiCache.lyricsBrowseId(for: videoId) {
            return cached
        }
        return try await apiCache.coalesceLyricsBrowseId(for: videoId) {
            let next = try await self.innerTube.next(["videoId": videoId], authenticated: false, fieldMask: FieldMasks.lyricsNext)
            let browseId = Lyrics.browseId(in: next)
            if !Renderers.watchNextTabs(next).isEmpty {
                self.apiCache.storeLyricsBrowseId(browseId, for: videoId)
            }
            return browseId
        }
    }

    /// The track with its length, which the other sites need and home tiles lack, and the `next` answer read for it.
    private func withLength(_ track: Track) async throws -> (Track, JSON?) {
        guard track.duration == nil else { return (track, nil) }
        let locale = innerTube.currentLocale()
        let next = try await innerTube.next(
            ["videoId": track.id], authenticated: false, fieldMask: FieldMasks.lyricsNextWithLength, locale: locale
        )
        if !Renderers.watchNextTabs(next).isEmpty {
            apiCache.storeLyricsBrowseId(Lyrics.browseId(in: next), for: track.id)
        }
        var known = track
        known.duration = Self.queueLength(in: next, videoId: track.id)
        return (known, next)
    }

    /// Reads `lengthText` directly so `lyricsNextWithLength` can omit item titles, artists and thumbnails
    static func queueLength(in next: JSON, videoId: String) -> Int? {
        guard let panel = Renderers.watchNextTabs(next).lazy
            .map({ $0["content", "musicQueueRenderer", "content", "playlistPanelRenderer"] })
            .first(where: \.exists)
        else { return nil }
        for item in panel["contents"].array {
            let direct = item["playlistPanelVideoRenderer"]
            let renderer = direct.exists ? direct : item["playlistPanelVideoWrapperRenderer", "primaryRenderer", "playlistPanelVideoRenderer"]
            guard renderer["videoId"].string == videoId else { continue }
            return renderer["lengthText"].text.flatMap(Formatting.seconds)
        }
        return nil
    }

    /// The hub's lyrics, and lrc.red's when the hub has no word timing of Apple Music's kind. Neither waits on
    /// YouTube's, so both run alongside them.
    static func otherSites(
        for track: Track, excluding wrong: Set<LyricsSource> = [], wordsPreferred: Bool = true, hedgingAfter delay: Duration = .seconds(1.5),
        hub: @escaping @Sendable (Track, Set<String>, Bool) async -> LyricsHub.Found? = {
            await LyricsHub.lyrics(for: $0, ignoring: $1, wordsPreferred: $2)
        },
        lrcRed: @escaping @Sendable (Track) async -> Lyrics? = { await YTMusic.asked(.lrcRed, for: $0) }
    ) async -> LyricsHub.Found {
        await withTaskGroup(of: OtherSite?.self) { group in
            defer { group.cancelAll() }
            let ignored = Set(wrong.map(\.rawValue))
            group.addTask { .hub(await hub(track, ignored, wordsPreferred) ?? LyricsHub.Found()) }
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
                    guard asksLrcRedNow(&answer, for: track, wordsPreferred: wordsPreferred)
                        || (lrcRedAnswer != nil && !answer.answered.contains("binimum"))
                    else { return answer }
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
    /// Apple Music word timing (or without any synced lines when `wordsPreferred` is false)
    static func asksLrcRedNow(_ found: inout LyricsHub.Found, for track: Track, wordsPreferred: Bool = true) -> Bool {
        if found.answered.contains("binimum"), !LrcRed.searchesAsGiven(track) { found.answered.remove("binimum") }
        guard !found.answered.contains("binimum") else { return false }
        if !wordsPreferred, found.apple.contains(where: \.isSynced) || found.others.contains(where: \.isSynced) {
            return false
        }
        return !found.apple.contains(where: \.isWordSynced)
    }

    enum AndroidLyricsOutcome: Equatable, Sendable {
        case resolved(Lyrics?)
        case unresolved
    }

    /// Timed lines as the Android app is given them, else plain lyrics from the same answer before falling back to web
    func youtubeLyrics(videoId: String, next fetched: JSON? = nil) async throws -> Lyrics? {
        guard let browseId = try await lyricsBrowseId(videoId, next: fetched) else { return nil }
        return try await fetchYouTubeLyrics(
            browseId: browseId,
            android: { try await self.androidLyrics($0) },
            web: {
                try Lyrics(plain: await self.innerTube.browse(
                    $0, authenticated: false, fieldMask: FieldMasks.plainLyrics
                ))
            }
        )
    }

    func fetchYouTubeLyrics(
        browseId: String,
        android: (String) async throws -> AndroidLyricsOutcome,
        web: (String) async throws -> Lyrics?
    ) async throws -> Lyrics? {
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
            apiCache.storeTimedLyrics(plain, for: browseId)
        }
        return plain
    }

    /// Fetches `ANDROID_MUSIC /browse`, resolving timed, plain or "not available" in one round trip and caching for reuse
    func androidLyrics(_ browseId: String) async throws -> AndroidLyricsOutcome {
        if let cached = apiCache.timedLyrics(for: browseId) {
            return .resolved(cached)
        }
        return try await apiCache.coalesceAndroidLyrics(for: browseId) {
            let response = try await self.innerTube.post(
                "browse", body: ["browseId": browseId], client: .androidMusic,
                authenticated: false, retries: 0, fieldMask: FieldMasks.timedLyrics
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
