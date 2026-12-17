import Foundation

extension YTMusic {
    /// Lyrics found while a site was on hold or the hub's pass on its way are incomplete, not worth keeping
    public func lyricsHeld(since start: ContinuousClock.Instant) -> Bool {
        ([LyricsHub.host, LrcRed.host, LRCLIB.host, NetEase.host] + KuGou.hosts).contains { ThirdParty.shared.isHeld($0, at: start) }
            || HubPass.shared.missed(since: start)
    }

    /// YouTube's lyrics, or another site's better ones that agree with them, nil when there are none
    @concurrent
    package func lyrics(for track: Track, excluding wrong: Set<LyricsSource> = []) async throws -> Lyrics? {
        let cache = apiCache
        let request = APICache.LyricsRequest(track: LyricsRecording(track), excluding: wrong)
        return try await cache.songLyrics.value(for: request) { [self] in
            try await fetchLyrics(for: track, excluding: wrong, direct: cache.directLyrics)
        }
    }

    private func fetchLyrics(for track: Track, excluding wrong: Set<LyricsSource>, direct: DirectLyrics) async throws -> Lyrics? {
        // A music video's timing is its own, which other sites' songs needn't share.
        guard !track.isVideo else {
            if !wrong.contains(.youtube), let own = try await youtubeLyrics(videoId: track.id) { return own }
            return try await captions(videoId: track.id, excluding: wrong)
        }
        let track = try await withLength(track)
        async let sites = Self.otherSites(for: track, excluding: wrong, lrcRed: { await direct.lyrics(.lrcRed, for: $0) })
        // Asked even when reported wrong as only its failure shows the network is down, then neither shown nor checked against
        let youtube = try await youtubeLyrics(videoId: track.id)
        let own = wrong.contains(.youtube) ? nil : youtube
        let found = await sites
        let checked = Lyrics.checking(against: own)
        var apple = found.apple.compactMap(checked)
        var others = found.others.compactMap(checked)
        let plan = Self.waveTwoPlan(for: track, own: own, agreed: apple + others, answered: found.answered)
        let late = try await Self.runWaveTwo(for: track, plan: plan, excluding: wrong, own: own, checked: checked) { source, song in
            await direct.lyrics(source, for: song)
        }
        apple += late.apple
        others += late.others
        // Every source is in hand here, so censored words cost no extra request to fill
        if let chosen = Lyrics.chosen(youtube: own, apple: apple, others: others) {
            return chosen.uncensored(from: [own].compactMap(\.self) + apple + others)
        }
        return try await captions(videoId: track.id, excluding: wrong)
    }

    /// Runs direct wave-two lookups in a task group, cancelling slower peers once an unbeatable clean match lands
    static func runWaveTwo(
        for track: Track,
        plan: WaveTwoPlan,
        excluding wrong: Set<LyricsSource>,
        own: Lyrics?,
        checked: ((Lyrics?) -> Lyrics?)? = nil,
        direct: @escaping @Sendable (LyricsSource, Track) async -> Lyrics?
    ) async throws -> (apple: [Lyrics], others: [Lyrics]) {
        let sources: [LyricsSource] = [
            plan.lrcRed && !wrong.contains(.lrcRed) ? .lrcRed : nil,
            plan.kugou && !wrong.contains(.kugou) ? .kugou : nil,
            plan.lrclib && !wrong.contains(.lrclib) ? .lrclib : nil,
            plan.netease && !wrong.contains(.netease) ? .netease : nil,
        ].compactMap(\.self)
        guard !sources.isEmpty else {
            try Task.checkCancellation()
            return ([], [])
        }
        // Reuse the first round's split of YouTube's words when the caller already made one
        let checked = checked ?? Lyrics.checking(against: own)
        let agreedBySource = await withTaskGroup(of: (LyricsSource, Lyrics?).self) { group in
            for source in sources {
                group.addTask { (source, await direct(source, track)) }
            }
            var pending = Set(sources)
            var agreed: [LyricsSource: Lyrics] = [:]
            for await (source, raw) in group {
                pending.remove(source)
                if let matched = checked(raw) { agreed[source] = matched }
                if Self.waveTwoSettled(agreed: agreed, own: own, pending: pending) {
                    group.cancelAll()
                    break
                }
            }
            return agreed
        }
        // The other sites fold a cancellation into nil, which mustn't pass for their having none
        try Task.checkCancellation()
        let apple = [agreedBySource[.lrcRed]].compactMap(\.self)
        let others = [LyricsSource.kugou, .lrclib, .netease].compactMap { agreedBySource[$0] }
        return (apple, others)
    }

    /// Follows `Lyrics.chosen` order so no lower-ranked or censored match cancels a better peer or donor
    private static func waveTwoSettled(agreed: [LyricsSource: Lyrics], own: Lyrics?, pending: Set<LyricsSource>) -> Bool {
        if let best = agreed[.lrcRed], best.isWordSynced { return !best.hasCensoredWords }
        guard !pending.contains(.lrcRed) else { return false }
        if let best = agreed[.kugou], best.isWordSynced { return !best.hasCensoredWords }
        guard !pending.contains(.kugou) else { return false }
        if let higher = [agreed[.lrcRed], own, agreed[.kugou]].compactMap(\.self).first(where: \.isSynced) {
            return !higher.hasCensoredWords && !pending.contains(.lrclib)
        }
        return agreed[.lrclib].map { $0.isSynced && !$0.hasCensoredWords } ?? false
    }

    /// The video's captions, only once nothing else has the song, a failure is none, but a cancellation isn't
    private func captions(videoId: String, excluding wrong: Set<LyricsSource>) async throws -> Lyrics? {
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
        videoId: String, language: String, deadline: Duration = .seconds(6),
        fetch: @escaping @Sendable () async throws -> Lyrics?
    ) async -> Lyrics? {
        let key = "\(videoId)|\(language)"
        return try? await apiCache.captions.value(for: key, keep: { $0.map(DirectLyrics.fits) ?? true }) {
            switch await LyricsSite.withinResult(deadline, fetch) {
            case .answered(let lyrics):
                return lyrics
            case .failed:
                throw Task.isCancelled ? CancellationError() : YTMError.unreadable
            }
        }
    }

    struct WaveTwoPlan: Equatable, Sendable {
        let kugou: Bool
        let lrclib: Bool
        let lrcRed: Bool
        let netease: Bool
    }

    /// The hub tries the original names, so a shorter title or artist can still find a match
    private static func needsLRCLIB(for track: Track, answered: Set<String>) -> Bool {
        !answered.contains(LyricsSource.lrclib.rawValue) || !LRCLIB.searchesAsGiven(track)
    }

    static func waveTwoPlan(for track: Track, own: Lyrics?, agreed: [Lyrics], answered: Set<String>) -> WaveTwoPlan {
        let hasSynced = own?.isSynced == true || agreed.contains(where: \.isSynced)
        // KuGou is slow and often has another version, so it's asked only for word timing the rest lack
        let wantsWords = own != nil && !agreed.contains(where: \.isWordSynced)
        let wantsLines = !hasSynced && needsLRCLIB(for: track, answered: answered)
        // The hub stops at word timing before checking it, so lrc.red runs here when word timing is still needed
        let wantsLrcRed = wantsWords && !answered.contains("binimum")
        // NetEase has line timing alone, and the hub never asks it
        return WaveTwoPlan(kugou: wantsWords, lrclib: wantsLines, lrcRed: wantsLrcRed, netease: !hasSynced)
    }

    /// Unchecked as chosen by hand, reusing hub events for lrc.red and LRCLIB while fetching KuGou KRC directly
    @concurrent
    package func lyrics(for song: Track, from sources: Set<LyricsSource>) async -> [LyricsSource: Lyrics] {
        await lyrics(for: song, from: sources, existing: nil)
    }

    @concurrent
    private func lyrics(for song: Track, from sources: Set<LyricsSource>, existing: Lyrics?) async -> [LyricsSource: Lyrics] {
        guard !Task.isCancelled else { return [:] }
        var found: [LyricsSource: Lyrics] = [:]
        var needed = sources
        if let existing, let source = LyricsSource(of: existing), needed.contains(source) {
            found[source] = existing
            needed.remove(source)
        }
        guard !needed.isEmpty else { return found }
        let direct = apiCache.directLyrics
        // Only the other sites need the length
        let track = needed.isSubset(of: [.youtube, .captions]) ? song : ((try? await withLength(song)) ?? song)
        guard !Task.isCancelled else { return [:] }
        let wantsCaptions = needed.contains(.captions)
        // A song's captions cost a player call and a download, so they're only asked once no real lyrics turn up
        async let videoCaptions = wantsCaptions && track.isVideo ? await youtubeCaptions(videoId: track.id) : nil
        var fetched = await Self.fetchSources(
            for: track,
            needed: needed.subtracting([.captions]),
            existingKuGou: found[.kugou],
            hub: { await LyricsHub.lyrics(for: $0, awaiting: $1) },
            direct: { await direct.lyrics($0, for: $1) },
            youtube: { try? await self.youtubeLyrics(videoId: track.id) }
        )
        guard !Task.isCancelled else { return [:] }
        if track.isVideo {
            fetched[.captions] = await videoCaptions
        } else if wantsCaptions, found.isEmpty, fetched.isEmpty {
            fetched[.captions] = await youtubeCaptions(videoId: track.id)
        }
        return found.merging(fetched) { _, new in new }
    }

    static func fetchSources(
        for track: Track,
        needed: Set<LyricsSource>,
        existingKuGou: Lyrics? = nil,
        hub: @escaping @Sendable (Track, Set<String>) async -> LyricsHub.Found?,
        direct: @escaping @Sendable (LyricsSource, Track) async -> Lyrics?,
        youtube: @escaping @Sendable () async -> Lyrics?
    ) async -> [LyricsSource: Lyrics] {
        guard !Task.isCancelled else { return [:] }
        var found: [LyricsSource: Lyrics] = [:]
        let fromHub = needed.intersection(LyricsSource.hubOnly)
        // Automatic may already hold KuGou's lines from the hub, only a direct KRC can add word timing
        let wantsKuGou = existingKuGou.map { !$0.isWordSynced } ?? needed.contains(.kugou)
        let hubReused = needed.subtracting([.youtube, .kugou])
        // The hub never answers for these, so it isn't kept waiting on them
        let hubAwaited = needed.subtracting([.youtube, .netease, .captions])
        async let hubTask = fromHub.isEmpty ? nil : hub(track, Set(hubAwaited.map(\.rawValue)))
        async let kugouTask = wantsKuGou ? direct(.kugou, track) : nil
        async let neteaseTask = needed.contains(.netease) ? direct(.netease, track) : nil
        async let ownTask = needed.contains(.youtube) ? youtube() : nil
        let hubResult = await hubTask
        guard !Task.isCancelled else { return [:] }
        if let hubResult {
            for source in hubReused {
                if let lyrics = hubResult.byProvider[source.rawValue] { found[source] = lyrics }
            }
        }
        let directSources = missingDirectSources(requested: needed.subtracting([.kugou, .netease]), found: found, hub: hubResult, for: track)
        if !directSources.isEmpty {
            let directResults = await withTaskGroup(of: (LyricsSource, Lyrics?).self) { group in
                for source in directSources { group.addTask { (source, await direct(source, track)) } }
                return await group.reduce(into: [LyricsSource: Lyrics]()) { $0[$1.0] = $1.1 }
            }
            for (source, lyrics) in directResults { found[source] = lyrics }
        }
        if let netease = await neteaseTask { found[.netease] = netease }
        let directKugou = await kugouTask
        if let existingKuGou, directKugou?.isWordSynced != true {
            found[.kugou] = existingKuGou
        } else if let kugou = directKugou ?? (needed.contains(.kugou) ? hubResult?.byProvider[LyricsSource.kugou.rawValue] : nil) {
            found[.kugou] = kugou
        }
        if let own = await ownTask { found[.youtube] = own }
        return found
    }

    /// Each source's lyrics for the source picker, a song's captions only if no site has it, reusing `existing` when loaded
    @concurrent
    public func lyricsSources(for song: Track, existing: Lyrics? = nil) async -> [LyricsSource: Lyrics] {
        let found = await lyrics(for: song, from: Set(LyricsSource.allCases), existing: existing)
        guard !Task.isCancelled else { return [:] }
        let all = Array(found.values)
        return found.mapValues { $0.uncensored(from: all) }
    }

    /// A search result picked by hand, asked for again by its ID once it's no longer cached
    @concurrent
    package func lyrics(record: String, from source: LyricsSource) async -> Lyrics? {
        await LyricsSearch.lyrics(record: record, from: source)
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
            case .kugou, .netease: true
            case .lrcRed: !LrcRed.searchesAsGiven(track) || !answered.contains(source.rawValue)
            case .lrclib: needsLRCLIB(for: track, answered: answered)
            case .youtube, .betterLyrics, .spicyLyrics, .qqMusic, .captions: false
            }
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

    func lyricsBrowseId(_ videoId: String) async throws -> String? {
        try await lyricsBrowseId(videoId, in: apiCache)
    }

    private func lyricsBrowseId(_ videoId: String, in cache: APICache) async throws -> String? {
        if let cached = cache.lyricsBrowseId(for: videoId) { return cached }
        return try await cache.coalesceLyricsBrowseId(for: videoId) { [innerTube] in
            let next = try await innerTube.next(["videoId": videoId], authenticated: false, fieldMask: FieldMasks.lyricsNext)
            return cache.storeTabIds(from: next, for: videoId) ?? nil
        }
    }

    /// The song's Related tab, songs, playlists and artists like it, none when it has no tab
    @concurrent
    public func related(videoId: String) async throws -> [Section] {
        let id = try Self.videoId(videoId)
        guard let browseId = try await relatedBrowseId(id) else { return [] }
        let locale = innerTube.currentLocale()
        return try await apiCache.related.value(for: APICache.localeKey(browseId, locale)) {
            let response = try await self.innerTube.browse(browseId, authenticated: false, fieldMask: FieldMasks.related, locale: locale)
            return Renderers.related(in: response, language: locale.hl)
        }
    }

    /// Rides the lyrics lookup, which joins a rating `/next` in flight and caches both tabs together
    private func relatedBrowseId(_ videoId: String) async throws -> String? {
        let cache = apiCache
        if let cached = cache.relatedBrowseId(for: videoId) { return cached }
        _ = try await lyricsBrowseId(videoId, in: cache)
        return cache.relatedBrowseId(for: videoId) ?? nil
    }

    /// Home tiles often lack the length the lyrics sites need
    func withLength(_ track: Track) async throws -> Track {
        guard track.duration == nil else { return track }
        let cache = apiCache
        var known = track
        if let duration = cache.duration(for: track.id) {
            known.duration = duration
            return known
        }
        let id = track.id
        known.duration = try await cache.lengths.value(for: id) { [innerTube] in
            if let duration = cache.duration(for: id) { return (duration, cache.lyricsBrowseId(for: id)) }
            let next = try await innerTube.next(["videoId": id], authenticated: false, fieldMask: FieldMasks.lyricsNextWithLength)
            let duration = Self.queueLength(in: next, videoId: id)
            cache.rememberDuration(duration, for: id)
            return (duration, cache.storeTabIds(from: next, for: id))
        }.duration
        return known
    }

    /// Reads `lengthText` directly so `lyricsNextWithLength` can omit item titles, artists and thumbnails
    static func queueLength(in next: JSON, videoId: String) -> Int? {
        guard let panel = Renderers.watchNextTabs(next).lazy
            .map({ $0["content", "musicQueueRenderer", "content", "playlistPanelRenderer"] })
            .first(where: \.exists)
        else { return nil }
        for item in panel["contents"].array {
            let renderer = Renderers.panelVideo(item)
            guard renderer["videoId"].string == videoId else { continue }
            return renderer["lengthText"].text.flatMap(Formatting.seconds)
        }
        return nil
    }

    /// The hub's lyrics, and lrc.red's when the hub has no word timing of Apple Music's kind. Neither waits on
    /// YouTube's, so both run alongside them.
    static func otherSites(
        for track: Track, excluding wrong: Set<LyricsSource> = [], hedgingAfter delay: Duration = .seconds(1.5),
        hub: @escaping @Sendable (Track, Set<String>) async -> LyricsHub.Found? = { await LyricsHub.lyrics(for: $0, ignoring: $1) },
        lrcRed: @escaping @Sendable (Track) async -> Lyrics?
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
                    guard asksLrcRedNow(&answer, for: track)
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
    /// Apple Music word timing
    static func asksLrcRedNow(_ found: inout LyricsHub.Found, for track: Track) -> Bool {
        if found.answered.contains("binimum"), !LrcRed.searchesAsGiven(track) { found.answered.remove("binimum") }
        guard !found.answered.contains("binimum") else { return false }
        return !found.apple.contains(where: \.isWordSynced)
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
