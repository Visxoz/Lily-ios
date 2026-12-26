import Foundation
import os
import YTMAudio
import YTMCore

extension PlayerController {
    /// Captures the settings and account now, so the work can run again off the main actor. A `guess` never
    /// asks Monochrome, which is sent only songs played or up next; `youtube` is a guess's stream for it to better
    func resolver(
        for track: Track, guess: Bool = false,
        youtube guessed: (@Sendable () async throws -> ResolvedStream)? = nil
    ) -> @Sendable () async throws -> ResolvedStream {
        let (chooser, quality, signedIn) = (chooser, streamQuality, signedIn)
        let (videoId, upload, video) = (track.id, track.isUpload, track.isVideo)
        let wantPremium = signedIn && quality == .high && !video && playback.forceFree != videoId
        let reopening = playback.reopening(videoId)
        // Uploads still get 256 kbps without Premium, while regular songs on a free account reuse any copy
        let premiumCopy = wantPremium && (upload || chooser.status != .notPremium)
        let resolve: @Sendable () async throws -> ResolvedStream = {
            try await chooser.resolve(
                videoId: videoId, wantPremium: wantPremium, signedIn: signedIn, quality: quality, upload: upload, counting: !guess,
                reopening: reopening, video: video
            )
        }
        // Uploads play only signed in, so signed out the chooser refuses one before its cached copy could play
        let youtube: @Sendable () async throws -> ResolvedStream = if let guessed { guessed } else if upload && !signedIn { resolve } else {
            cachedFallback(for: videoId, quality: quality, premiumPath: premiumCopy, resolve)
        }
        // Not on the free retry, which follows a lossless copy failing
        guard !guess, losslessWanted, playback.forceFree != videoId else {
            if let reason = losslessSkipped(guess: guess) { Monochrome.note(reason, for: videoId) }
            return youtube
        }
        // Asked alongside YouTube, whose stream plays should Monochrome have nothing sure, or not have answered soon after;
        // a song listed without its length, as a shelf's tiles are, waits for YouTube's to be matched against
        return {
            try await withThrowingTaskGroup(of: LosslessRace.self) { group in
                if track.duration != nil { group.addTask { .lossless(await Monochrome.stream(for: track)) } }
                group.addTask { .youtube(try await youtube()) }
                var (stream, found, answered): (ResolvedStream?, Monochrome.Found?, Bool) = (nil, nil, false)
                while let part = try await group.next() {
                    switch part {
                    case .youtube(let resolved):
                        stream = resolved
                        if track.duration == nil {
                            if let timed = Self.timed(track, by: resolved) {
                                group.addTask { .lossless(await Monochrome.stream(for: timed)) }
                            } else {
                                answered = true
                            }
                        }
                        if !answered { group.addTask { try? await Task.sleep(for: Self.losslessGrace); return .late } }
                    case .lossless(let lossless): (found, answered) = (lossless, true)
                    case .late:
                        answered = true
                        Monochrome.note(.late, for: track.id)
                    }
                    guard let stream, answered else { continue }
                    group.cancelAll()
                    guard let found, let duration = stream.duration ?? track.duration.map(Double.init) else { return stream }
                    return ResolvedStream(lossless: found, over: stream, duration: duration)
                }
                throw CancellationError()
            }
        }
    }

    /// How long a song with YouTube's stream ready waits on Monochrome, rather than its whole deadline
    static let losslessGrace = Duration.seconds(2)

    /// `track` with YouTube's own length for one listed without, never Monochrome's, so the match keeps its reference
    nonisolated static func timed(_ track: Track, by stream: ResolvedStream) -> Track? {
        guard let length = stream.duration, length > 0, let seconds = Int(exactly: length.rounded()) else { return nil }
        var timed = track
        timed.duration = seconds
        return timed
    }

    private enum LosslessRace: Sendable {
        case youtube(ResolvedStream)
        case lossless(Monochrome.Found?)
        case late
    }

    /// A guess's stream, resolved without asking Monochrome, when Lossless wants it asked now the song's wanted
    func guessedStream(_ prefetched: StreamPrefetcher.Prefetched?) -> (@Sendable () async throws -> ResolvedStream)? {
        guard let prefetched, prefetched.guessed, losslessWanted else { return nil }
        return { prefetched.stream }
    }

    /// The user's file, else a download, plays even online until it fails to play, then the song streams
    func localStream(_ videoId: String) -> StreamPrefetcher.Prefetched? {
        guard playback.forceFree != videoId else { return nil }
        let file = isJamSelection(videoId) ? nil : files.stream(for: videoId)
        guard let stream = file ?? downloads.stream(for: videoId) else { return nil }
        return .init(stream: stream, resolvedAt: .now, epoch: prefetcher.epoch)
    }

    /// Each item has its own ID, so a song queued after itself is told apart. A URL googlevideo refuses partway is
    /// refreshed only for the same file, so the download carries on from the same byte, with the issuing client's
    /// headers, as googlevideo checks them. The engine can't import YTMCore, so every URL passes the allowlist here.
    func audioItem(for track: Track, stream: ResolvedStream) throws(YTMError) -> AudioItem {
        if stream.url.isFileURL, isJamSelection(track.id), !downloads.holds(stream.url) { throw YTMError.blocked }
        itemSerial += 1
        let id = "\(track.id)#\(itemSerial)"
        let (key, bytes) = (DownloadedSong.key(videoId: track.id, itag: stream.itag), stream.contentLength)
        return try Self.audioItem(
            id: id, videoId: track.id, upload: track.isUpload, stream: stream,
            chooser: chooser, quality: streamQuality, signedIn: signedIn, local: downloads.holds(stream.url) || files.holds(stream.url),
            record: { Self.record(of: stream) }, analyses: automix?.analyses(for: key, bytes: bytes),
            analysed: { [weak self] analyses in
                Task { @MainActor in self?.keepAnalyses(analyses, for: key, bytes: bytes) }
            },
            refreshed: { [weak self] client in
                Task { @MainActor in self?.keepRefreshedClient(client, for: id) }
            }
        )
    }

    /// Only the playing and queued items' are kept, so items long gone don't pile up
    private func keepRefreshedClient(_ client: String?, for item: String) {
        var updated = refreshedClients.filter { $0.key == playback.itemID || $0.key == gapless.queued?.itemID }
        updated[item] = client
        if updated != refreshedClients { refreshedClients = updated }
    }

    /// `local` for a downloaded song's own file or the user's, the URLs the allowlist doesn't cover.
    nonisolated static func audioItem(
        id: String, videoId: String, upload: Bool, stream: ResolvedStream, chooser: StreamChooser, quality: AudioQuality,
        signedIn: Bool, local: Bool, record: (@Sendable () -> Data?)? = nil, analyses: AutomixAnalyses? = nil,
        analysed: (@Sendable (AutomixAnalyses) -> Void)? = nil, refreshed: (@Sendable (String?) -> Void)? = nil
    ) throws(YTMError) -> AudioItem {
        let head = stream.isLossless ? stream.losslessHead.flatMap { $0.count == Monochrome.headLength ? $0 : nil } : nil
        let pinned = head.map {
            AudioItem.Pinned(
                admits: HostAllowlist.allowsLossless, head: $0, total: stream.contentLength,
                reachable: { [url = stream.url] in await HostAllowlist.resolvesPublicly(url) },
                admitsAddress: HostAllowlist.admitsAddress
            )
        }
        guard local || (stream.isLossless ? HostAllowlist.allowsLossless(stream.url) && pinned != nil : HostAllowlist.allows(stream.url)) else {
            throw YTMError.blocked
        }
        // YouTube's loudness against its reference level, turned down or up while normalising.
        let loudness = -Float(stream.levelledLoudnessDb ?? 0)
        // The client of the URL last given, cut off should its fresh one be refused too.
        let client = OSAllocatedUnfairLock(initialState: stream.client)
        var item = AudioItem(
            id: id, url: stream.url, headers: stream.headers, contentLength: stream.contentLength,
            cacheKey: DownloadedSong.key(videoId: videoId, itag: stream.itag), loudnessDB: loudness,
            refresh: { again in
                // Never for a lossless copy, whose URL names no file to hold a fresh one to; recovery moves it to YouTube
                if stream.isLossless { throw YTMError.unreadable }
                let fresh = try await chooser.refresh(
                    videoId: videoId, wasPremium: stream.isPremium, itag: stream.itag,
                    cutOff: again ? client.withLock { $0 } : nil, signedIn: signedIn, quality: quality, upload: upload
                )
                client.withLock { $0 = fresh.client }
                guard fresh.itag == stream.itag, fresh.contentLength == stream.contentLength else { throw Self.otherFile }
                guard HostAllowlist.allows(fresh.url) else { throw YTMError.blocked }
                // A SABR address names no encode, so the URL's is checked against SABR's here
                if let sabr = fresh.sabr {
                    let lmt = URLComponents(url: stream.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "lmt" }?.value
                    guard lmt == String(sabr.lastModified) else { throw Self.otherFile }
                }
                refreshed?(fresh.client ?? fresh.webClient)
                return (url: fresh.url, headers: fresh.headers, fetch: chooser.sabrFetch(for: fresh))
            },
            record: record,
            fetch: local ? nil : chooser.sabrFetch(for: stream),
            analyses: analyses,
            analysed: analysed,
            cheapOnly: stream.isLossless,
            pinned: pinned
        )
        item.lastModified = stream.sabr?.lastModified
        if !local, !upload, stream.sabr == nil, !stream.isLossless {
            item.transfers = chooser.transfers(signedIn: signedIn, quality: quality)
        }
        return item
    }

    private nonisolated static let otherFile = YTMError(.unplayable, String(localized: "YouTube offered a different file partway through the song."))
}
