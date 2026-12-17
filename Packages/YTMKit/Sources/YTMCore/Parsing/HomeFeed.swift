import Foundation
import os
import Synchronization

/// The signed-in Home feed (`FEmusic_home`).
enum HomeFeed {
    /// Requests made for one page of the feed before giving up.
    static let attempts = 4
    /// Pages fetched at most after the first; the whole feed is five or six.
    static let continuations = 8
    static let listLimit = 10
    private static let speedDialId = "FEmusic_listen_again"
    static let speedDialTitle = "Speed dial"
    private static let songMixesTitle = "Song mixes"
    private static let mixedForYouTitle = "Mixed for you"
    /// Home's title for a shelf by where its More leads
    private static let titlesByMore = [speedDialId: speedDialTitle, "FEmusic_mixed_for_you": mixedForYouTitle]
    /// The shelves Home shows, in this order: those made from the account's own listening.
    static let shelfOrder = [
        speedDialTitle, songMixesTitle, "Forgotten favorites", "Trending songs for you", mixedForYouTitle,
        "Fresh finds, old favorites",
    ]
    /// Of `shelfOrder`, the song lists; the rest are carousels, but Speed dial.
    static let songShelves: Set = [songMixesTitle, "Trending songs for you"]
    /// The latest plays mixed into YouTube's Speed dial, which seldom has them, one after every `recentEvery` of its
    /// own picks, so they never lead it.
    static let recentPlays = 5
    static let recentEvery = 3
    /// Plays that make Speed dial when the feed has none: a first page beside the die.
    static let recentShelf = 8
    private static let shelfKinds: Set<String> = [
        "musicCarouselShelfRenderer", "musicImmersiveCarouselShelfRenderer", "musicShelfRenderer", "gridRenderer",
    ]

    /// YouTube refuses a share of signed-in feed requests in bursts with "400: invalid argument", then answers the
    /// same request a moment later.
    static func isRefusal(_ error: any Error) -> Bool {
        (error as? YTMError)?.status == 400
    }

    static func retryDelay(after attempt: Int) -> Duration {
        .milliseconds(300 * attempt)
    }

    /// Whether a failed Home is asked again rather than given up for the saved feed: a dropped connection or an odd
    /// answer, while under `attempts` and 20 seconds, as a timeout's own retries can take most of a minute.
    static func asksAgain(after error: any Error, attempt: Int, elapsed: Duration) -> Bool {
        guard let error = error as? YTMError, error.kind == .network || error.kind == .parse,
              !error.definiteOffline, !error.constrained
        else { return false }
        return attempt < attempts && elapsed < .seconds(20)
    }

    /// A page's shelves and the next page's token.
    typealias Shelves = (sections: [Section], next: String?)
    /// Shelves read from one or more pages, and how many.
    typealias Pages = (sections: [Section], next: String?, pages: Int)

    static func firstPage(_ response: JSON, language: String = InnerTube.english) throws -> Shelves {
        let list = response["contents", "singleColumnBrowseResultsRenderer", "tabs"][0]["tabRenderer", "content", "sectionListRenderer"]
        guard list.exists else { throw YTMError(.parse, String(localized: "YouTube sent Home in a shape the app doesn't know.")) }
        return (shelves(list, language: language), Renderers.continuation(list))
    }

    /// The first page's mood chips that open another Home feed, any leading elsewhere is left out.
    static func chips(_ response: JSON) -> [HomeChip] {
        Renderers.sectionList(in: response)["header", "chipCloudRenderer", "chips"].elements.compactMap { chip in
            let chip = chip["chipCloudChipRenderer"]
            let open = chip["navigationEndpoint", "browseEndpoint"]
            guard open["browseId"].string == "FEmusic_home", let params = open["params"].string, !params.isEmpty,
                  let title = chip["text"].text, !title.isEmpty
            else { return nil }
            return HomeChip(title: title, params: params)
        }
    }

    /// A mood chip's feed is its own, so every shelf shows as it comes, with `pagesLeft` more pages to ask for at most.
    static func mood(_ page: Shelves, pagesLeft: Int) -> Page {
        let more = page.next.flatMap { pagesLeft > 0 ? Continuation.moodShelves(token: $0, pagesLeft: pagesLeft) : nil }
        return Page(sections: playingOn(page.sections), more: more)
    }

    static func nextPage(_ response: JSON, language: String = InnerTube.english) -> Shelves {
        let list = response["continuationContents", "sectionListContinuation"]
        return (shelves(list, language: language), Renderers.continuation(list))
    }

    private static func shelves(_ list: JSON, language: String) -> [Section] {
        let context = ItemContext(subtitles: .asShown, musicVideosOnly: true, language: language)
        return list["contents"].elements.compactMap { wrapped -> Section? in
            guard let kind = wrapped.onlyValue?.key, shelfKinds.contains(kind) else { return nil }
            guard let parsed = Renderers.section(wrapped, context: context) else { return nil }
            switch withKnownTitle(parsed) {
            case .tracks(var shelf):
                shelf.tracks = Array(shelf.tracks.prefix(listLimit))
                if !shelfOrder.contains(shelf.title), isSongMixes(wrapped) { shelf.title = songMixesTitle }
                return .tracks(shelf)
            case .cards(var shelf):
                if language != InnerTube.english, !shelf.cards.isEmpty, !shelfOrder.contains(shelf.title), hasAvatarHeader(wrapped) {
                    shelf.title = speedDialTitle
                    shelf.layout = .speedDial
                }
                return .cards(shelf)
            }
        }
    }

    private static func hasAvatarHeader(_ wrapped: JSON) -> Bool {
        guard let header = wrapped.onlyValue?.value["header"].onlyValue?.value else { return false }
        guard Thumbnail.list(in: header).exists else { return false }
        let titleEndpoint = header["title"].runs.first?["navigationEndpoint"] ?? .missing
        return Renderers.page(titleEndpoint) == nil
    }

    private static func isSongMixes(_ wrapped: JSON) -> Bool {
        let row = wrapped.onlyValue?.value["contents"][0]["musicResponsiveListItemRenderer"] ?? .missing
        let title = Renderers.columnText(row["flexColumns"][0]).runs.first ?? .missing
        return title["navigationEndpoint", "watchEndpoint", "playlistId"].string?.hasPrefix("RDAMVM") == true
    }

    private static func withKnownTitle(_ section: Section) -> Section {
        switch section {
        case .tracks(var shelf):
            if let known = YouTubeLocale.homeShelfTitle(for: shelf.title) {
                shelf.title = known
            }
            return .tracks(shelf)
        case .cards(var shelf):
            guard !shelf.cards.isEmpty else { return section }
            if let known = YouTubeLocale.homeShelfTitle(for: shelf.title) {
                shelf.title = known
            }
            if case .browse(let id, _)? = shelf.more, let title = titlesByMore[id] {
                shelf.title = title
            }
            if shelf.title == speedDialTitle {
                shelf.layout = .speedDial
            }
            return .cards(shelf)
        }
    }

    /// YouTube reorders shelves each load, so each in `shelfOrder` waits for those above it and Home never moves, once `done`
    /// only they are kept, or the whole feed if none came, and another song list stands in for a missing Song mixes
    static func release(_ held: inout [Section], after shown: [Section], done: Bool) -> [Section] {
        var out: [Section] = []
        if done, shown.isEmpty, !held.contains(where: { shelfOrder.contains($0.title) }) {
            out = held
            held = []
        }
        for title in shelfOrder {
            guard !shown.contains(where: { $0.title == title }), !out.contains(where: { $0.title == title }) else { continue }
            if let index = held.firstIndex(where: { $0.title == title })
                ?? (done && title == songMixesTitle ? held.firstIndex(where: isUnknownSongs) : nil) {
                out.append(held.remove(at: index))
            } else if !done {
                break
            }
        }
        if done { held = [] }
        return playingOn(out)
    }

    /// Song lists play on as a radio, as YouTube Music's Home does.
    private static func playingOn(_ sections: [Section]) -> [Section] {
        sections.map { section in
            guard case .tracks(var shelf) = section else { return section }
            shelf.mode = .radio
            return .tracks(shelf)
        }
    }

    private static func isUnknownSongs(_ section: Section) -> Bool {
        if case .tracks = section { !shelfOrder.contains(section.title) } else { false }
    }

    /// Whether every shelf Home shows has arrived, after which nothing later in the feed can show.
    static func isComplete(_ sections: [Section]) -> Bool {
        shelfOrder.allSatisfy { title in sections.contains { $0.title == title } }
    }

    /// A whole feed, such as the saved one, as `release` shows it; one saved by an earlier version has Listen again
    /// and Quick picks under those names.
    static func arranged(_ sections: [Section]) -> [Section] {
        var held = sections.map(withKnownTitle)
        return release(&held, after: [], done: true)
    }

    /// Mixes up to `recentPlays` of `recent` into Speed dial, keeping its length, skipping ones it has, which stay
    /// where they are, with no Speed dial, makes one of `recentShelf`. Anything in `hidden` stays out of it.
    static func addingRecent(_ sections: [Section], recent: [Track], hiding hidden: Set<String> = []) -> [Section] {
        var sections = sections
        let recent = hidden.isEmpty ? recent : recent.filter { !hidden.contains($0.id) }
        if let index = sections.firstIndex(where: { if case .cards(let s) = $0 { s.layout == .speedDial } else { false } }),
           case .cards(var shelf) = sections[index] {
            let before = shelf.cards.count
            shelf.cards.removeAll { hidden.contains($0.id) }
            if !shelf.cards.isEmpty {
                let count = shelf.cards.count
                let picked = Set(shelf.cards.map(\.id))
                let slots = stride(from: recentEvery, to: count, by: recentEvery + 1).prefix(recentPlays)
                let unpicked = recent.lazy.filter { !picked.contains($0.id) }
                let fresh = Array(zip(slots, unpicked))
                // In ascending order, each lands at its final index, YouTube's last picks drop off.
                for (slot, track) in fresh { shelf.cards.insert(Card(song: track), at: slot) }
                shelf.cards.removeLast(fresh.count)
                // More recent plays fill the gaps hidden tiles left, so it doesn't shrink
                shelf.cards += unpicked.dropFirst(fresh.count).prefix(before - count).map(Card.init(song:))
                sections[index] = .cards(shelf)
                return sections
            }
            // Every tile hidden, so it's rebuilt from recent plays like there never was one
            sections.remove(at: index)
        }
        let cards = recent.prefix(recentShelf).map(Card.init(song:))
        if !cards.isEmpty { sections.insert(.cards(CardSection(title: speedDialTitle, cards: cards, layout: .speedDial)), at: 0) }
        return sections
    }

    /// YouTube can send Trending songs for you as a copy of Song mixes, so a track list drops songs an earlier one
    /// has, and goes if none are left.
    static func withoutRepeats(_ sections: [Section]) -> [Section] {
        var seen: Set<String> = []
        return sections.compactMap { section in
            guard case .tracks(var shelf) = section else { return section }
            shelf.tracks.removeAll { seen.contains($0.id) }
            seen.formUnion(shelf.tracks.map(\.id))
            return shelf.tracks.isEmpty ? nil : .tracks(shelf)
        }
    }
}

extension Page {
    /// Applied as Home shows rather than as it loads, so a Home from the cache or the disk has what played since too,
    /// and repeats no list's songs.
    public func withRecentPlays(_ recent: [Track], hiding hidden: Set<String>) -> Page {
        var page = self
        page.sections = HomeFeed.addingRecent(HomeFeed.withoutRepeats(sections), recent: recent, hiding: hidden)
        return page
    }
}

/// One in-flight group of Home continuation pages, safe to hand from `personalHome` to `loadStep`
final class HomeBatch: Sendable {
    typealias Fetch = @Sendable (_ token: String, _ attempts: Int) async throws -> HomeFeed.Shelves

    private static let log = Logger(subsystem: "Lily", category: "Home")

    let tokens: [String]
    let locale: ContentLocale
    let created: ContinuousClock.Instant
    /// True for a tail split off after early release, whose first page ran with fewer attempts
    let sliced: Bool
    private let tasks: [Task<Result<HomeFeed.Shelves, any Error>, Never>]

    init(
        tokens: [String], locale: ContentLocale, created: ContinuousClock.Instant = .now,
        sliced: Bool = false, tasks: [Task<Result<HomeFeed.Shelves, any Error>, Never>]
    ) {
        self.tokens = tokens
        self.locale = locale
        self.created = created
        self.sliced = sliced
        self.tasks = tasks
    }

    static func start(tokens: [String], locale: ContentLocale, fetch: @escaping Fetch) -> HomeBatch {
        let tasks = tokens.enumerated().map { index, token in
            let attempts = index == 0 ? HomeFeed.attempts : HomeFeed.madePageAttempts
            return Task<Result<HomeFeed.Shelves, any Error>, Never> {
                do {
                    return .success(try await fetch(token, attempts))
                } catch {
                    return .failure(error)
                }
            }
        }
        return HomeBatch(tokens: tokens, locale: locale, tasks: tasks)
    }

    func cancel(from index: Int = 0) {
        guard index < tasks.count else { return }
        for task in tasks[index...] { task.cancel() }
    }

    /// Reads pages in order until `unlocked` fires, a page fails or tokens diverge, returning any unused in-flight tail
    func read(
        retry: Fetch? = nil,
        stopWhen unlocked: ([Section], String?, Int) -> Bool = { _, _, _ in false }
    ) async throws -> (pages: HomeFeed.Pages, remaining: HomeBatch?) {
        var sections: [Section] = []
        var next: String?
        for index in tokens.indices {
            try Task.checkCancellation()
            var answer = await tasks[index].value
            try Task.checkCancellation()
            // A split-off tail ran with fewer attempts, so give a refusal the rest of its budget
            if index == 0, sliced, case .failure(let error) = answer, HomeFeed.isRefusal(error), let retry {
                let extra = max(1, HomeFeed.attempts - HomeFeed.madePageAttempts)
                do {
                    answer = .success(try await retry(tokens[0], extra))
                } catch {
                    try Task.checkCancellation()
                    answer = .failure(error)
                }
            }
            let page: HomeFeed.Shelves
            do {
                page = try answer.get()
            } catch {
                cancel(from: index + 1)
                guard index > 0 else { throw error }
                return ((sections, next, index), nil)
            }
            sections += page.sections
            next = page.next
            let read = index + 1
            let leadsOn = read >= tokens.count || page.next == tokens[read]
            if !leadsOn {
                // Nil ends the feed; another token means our guessed tokens drifted
                if page.next != nil { Self.log.debug("Home's tokens no longer match the pages made") }
                cancel(from: read)
                return ((sections, next, read), nil)
            }
            if unlocked(sections, next, read) {
                let tail: HomeBatch? = read < tokens.count
                    ? HomeBatch(
                        tokens: Array(tokens[read...]), locale: locale, created: created,
                        sliced: true, tasks: Array(tasks[read...])
                    )
                    : nil
                return ((sections, next, read), tail)
            }
        }
        return ((sections, next, tokens.count), nil)
    }
}

/// Holds a couple of started Home batches so the next load step doesn't wait
final class HomePrefetch: Sendable {
    private static let limit = 2

    private struct State: Sendable {
        var entries: [HomeBatch] = []
        var expiry: Task<Void, Never>?
        var expiryGeneration: UInt64 = 0
    }

    private let maxAge: Duration
    private let state = Mutex(State())

    init(maxAge: Duration = .seconds(60)) {
        self.maxAge = maxAge
    }

    deinit {
        clear()
    }

    func store(_ batch: HomeBatch) {
        let now = ContinuousClock.now
        guard let token = batch.tokens.first, batch.created.duration(to: now) < maxAge else {
            batch.cancel()
            return
        }
        let (cancelled, oldExpiry): ([HomeBatch], Task<Void, Never>?) = state.withLock { state in
            var cancelled = removeExpired(from: &state.entries, now: now)
            state.entries.removeAll { existing in
                guard existing.tokens.first == token else { return false }
                cancelled.append(existing)
                return true
            }
            while state.entries.count >= Self.limit {
                cancelled.append(state.entries.removeFirst())
            }
            state.entries.append(batch)
            return (cancelled, rescheduleExpiry(in: &state, now: now))
        }
        oldExpiry?.cancel()
        for stale in cancelled { stale.cancel() }
    }

    func take(token: String, locale: ContentLocale) -> HomeBatch? {
        let now = ContinuousClock.now
        let (batch, expired, oldExpiry): (HomeBatch?, [HomeBatch], Task<Void, Never>?) = state.withLock { state in
            let expired = removeExpired(from: &state.entries, now: now)
            let taken = state.entries
                .firstIndex { $0.tokens.first == token && $0.locale == locale }
                .map { state.entries.remove(at: $0) }
            let oldExpiry = taken != nil || !expired.isEmpty ? rescheduleExpiry(in: &state, now: now) : nil
            return (taken, expired, oldExpiry)
        }
        oldExpiry?.cancel()
        for stale in expired { stale.cancel() }
        return batch
    }

    func clear() {
        let (entries, expiry): ([HomeBatch], Task<Void, Never>?) = state.withLock { state in
            let old = (state.entries, state.expiry)
            state.entries.removeAll()
            state.expiry = nil
            state.expiryGeneration &+= 1
            return old
        }
        expiry?.cancel()
        for batch in entries { batch.cancel() }
    }

    private func expire(generation: UInt64) {
        let now = ContinuousClock.now
        let expired: [HomeBatch] = state.withLock { state in
            guard state.expiryGeneration == generation else { return [] }
            state.expiry = nil
            let expired = removeExpired(from: &state.entries, now: now)
            _ = rescheduleExpiry(in: &state, now: now)
            return expired
        }
        for stale in expired { stale.cancel() }
    }

    private func removeExpired(from entries: inout [HomeBatch], now: ContinuousClock.Instant) -> [HomeBatch] {
        var expired: [HomeBatch] = []
        entries.removeAll { batch in
            guard batch.created.duration(to: now) >= maxAge else { return false }
            expired.append(batch)
            return true
        }
        return expired
    }

    private func rescheduleExpiry(in state: inout State, now: ContinuousClock.Instant) -> Task<Void, Never>? {
        let previous = state.expiry
        state.expiryGeneration &+= 1
        guard let oldest = state.entries.min(by: { $0.created < $1.created }) else {
            state.expiry = nil
            return previous
        }
        let generation = state.expiryGeneration
        let wait = maxAge - oldest.created.duration(to: now)
        state.expiry = Task { [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled, let self else { return }
            self.expire(generation: generation)
        }
        return previous
    }
}
