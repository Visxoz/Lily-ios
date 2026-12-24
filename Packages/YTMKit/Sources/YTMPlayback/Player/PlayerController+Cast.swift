import Foundation
import YTMCore

/// A Cast device playing in the phone's place
public struct Casting: Equatable, Sendable {
    public let device: CastDevice
    /// False while it connects, or joins again after the connection dropped
    public internal(set) var connected = false
    /// Nil until the device says
    public internal(set) var volume: CastVolume?
}

/// Pending Cast queue sync entry, kept at file scope for Swift 6 Sendable conformance
private struct CastPending: Sendable {
    let entry: Int
    let video: String
    let title: String
    let reused: CastLink.Sent?
    let resolve: @Sendable () async throws -> CastItem
}

/// The open session and what the receiver holds, never observed
struct CastLink {
    /// A song sent, by the queue entry it came from
    struct Sent: Sendable {
        let entry: Int
        /// The song's video, as picking another version keeps its entry
        let video: String
        let item: CastItem
        let resolved = ContinuousClock.now
        /// Refused by the receiver, so it's resolved afresh next time
        var failed = false

        func reusable(for video: String) -> Bool {
            !failed && self.video == video && .now - resolved < StreamPrefetcher.freshFor
        }
    }

    let session: CastSession
    var listening: Task<Void, Never>?
    var loading: Task<Void, Never>?
    var syncing: Task<Void, Never>?
    /// The queue changed mid-sync, so it syncs again after
    var resync = false
    /// What the receiver holds, in its order
    var sent: [Sent] = []
    /// Resolved for a load that never reached the receiver, reused by the next
    var spare: [Sent] = []
    /// Entries no receiver can play, left out
    var skipped: Set<Int> = []
    /// The entry last loaded or jumped to, until the receiver says it plays it, so late word on the one before is ignored
    var expecting: Int?
    /// The entry the receiver last said it plays, which a jump can't restart
    var confirmed: Int?
    /// Echoes of levels from before the finger last moved would drag the bar back
    var volumeSetAt: ContinuousClock.Instant?
    /// The last seek until the receiver reports near it, as statuses sent before it took the seek would drag the bar back
    var seeked: (at: ContinuousClock.Instant, to: Double)?
    /// Play or pause pressed while rejoining, sent once joined
    var wanted: Bool?
    var state = CastMediaStatus.State.idle
    var position = 0.0
    var reportedAt = ContinuousClock.now

    /// Where the receiver has got to, run on from its last report while it plays
    var now: Double {
        state == .playing ? position + (ContinuousClock.now - reportedAt).seconds : position
    }

    mutating func hold(at position: Double, _ state: CastMediaStatus.State) {
        self.position = position
        self.state = state
        reportedAt = .now
    }
}

extension PlayerController {
    /// Songs the receiver holds past the one playing, so it plays on while iOS suspends Lily
    static let castAhead = 3
    private static let volumeSettle = Duration.seconds(1)
    private static let seekSettle = Duration.seconds(2)
    /// Seconds from a seek's target within which the receiver's position counts as having taken it
    private static let seekNear = 1.0
    private nonisolated static let uncastable = YTMError(.unplayable, String(localized: "Cast devices can't play this song's stream."))

    /// Stops the phone's own sound and carries the song on there
    public func startCasting(to device: CastDevice) {
        guard jam == nil else { return }
        endStorySoundtrack()
        stopCasting()
        casting = Casting(device: device)
        castOpening = Task { [weak self] in
            let opened = await Result { try await CastSession.open(device) }
            guard !Task.isCancelled, let self else {
                if case .success(let session) = opened { await session.close(stoppingApp: true) }
                return
            }
            castOpening = nil
            switch opened {
            case .success(let session): castBegan(session)
            case .failure(let error):
                casting = nil
                say(String(localized: "Couldn't cast to \(device.name): \(sentence(for: error))"))
            }
        }
    }

    /// Back to the phone, paused where the receiver got to
    public func stopCasting() {
        castOpening?.cancel()
        castOpening = nil
        if let session = castLink?.session { Task { await session.close(stoppingApp: true) } }
        castEnded(lost: false)
    }

    public func setCastVolume(_ volume: CastVolume) {
        guard let session = castLink?.session else { return }
        casting?.volume = volume
        castLink?.volumeSetAt = .now
        Task { await session.setVolume(volume) }
    }

    /// `old` is the link lost, whose queue the rejoined receiver still holds
    private func castBegan(_ session: CastSession, rejoining old: CastLink? = nil) {
        let (position, playing) = (currentTime, isPlaying)
        var link = CastLink(session: session)
        // A load cut off by the drop goes again, from the songs it resolved
        let restart = old.map { $0.loading != nil || $0.expecting != nil } ?? true
        if let old {
            link.skipped = old.skipped
            link.hold(at: old.now, old.state)
            if restart {
                link.spare = old.sent
            } else {
                link.sent = old.sent
                link.seeked = old.seeked
            }
        } else {
            stop()
        }
        castLink = link
        // A receiver can't lap, so the loop goes with the phone's sound
        clearLoopState()
        castLink?.listening = Task { [weak self] in
            for await update in session.updates {
                self?.castUpdated(update)
            }
            if self?.castLink?.session === session { self?.castLost(session) }
        }
        casting?.connected = true
        // Otherwise the receiver's status says where it got to
        if restart, let track = queue.current.map({ withPickedVersion($0) }) {
            castStart(track, from: position, playing: playing)
        } else if let wanted = old?.wanted {
            // The session holds it until the receiver names its media session
            Task { await session.setPlaying(wanted) }
        }
    }

    /// Joins the player again once, as iOS suspending Lily may drop the connection while the TV plays on
    private func castLost(_ session: CastSession) {
        guard let device = casting?.device, let link = castLink else { return castEnded(lost: true) }
        link.loading?.cancel()
        link.syncing?.cancel()
        casting?.connected = false
        castOpening = Task { [weak self] in
            var rejoined: CastSession?
            if let app = await session.appSession { rejoined = try? await CastSession.open(device, rejoining: app) }
            guard !Task.isCancelled, let self else {
                await rejoined?.close(stoppingApp: true)
                return
            }
            castOpening = nil
            guard let joined = rejoined, let old = castLink else { return castEnded(lost: true) }
            castBegan(joined, rejoining: old)
        }
    }

    /// Casting's `startCurrent`: shows the song and moves the receiver to it, by a jump when it holds it and should
    /// play at once, else by a load reusing what's resolved
    func castStart(_ track: Track, from position: Double, playing: Bool = true) {
        guard let link = castLink, let at = queue.currentIndex else { return }
        let entry = queue.entries[at].id
        playback.generation += 1
        playback.duration = track.seconds
        playback.resume = nil
        playback.currentPremium = false
        if stream != nil { stream = nil }
        present(track, at: position, playing: playing)
        link.loading?.cancel()
        link.syncing?.cancel()
        castLink?.loading = nil
        castLink?.syncing = nil
        castLink?.resync = false
        castLink?.expecting = entry
        castLink?.seeked = nil
        castLink?.hold(at: position, .idle)
        if !isBuffering { isBuffering = true }
        // Sent once joined again
        guard casting?.connected == true else { return }
        let session = link.session
        let pool = link.spare + link.sent
        let reuse = { (entry: Int, video: String) in pool.last { $0.entry == entry && $0.reusable(for: video) } }
        let reused = reuse(entry, track.id)
        let following = castWanted(after: at).map { reuse($0.entry, $0.track.id) }.prefix { $0 != nil }.compactMap { $0 }
        // Only on to another item of a receiver playing, as a jump isn't promised to restart one or wake an idle one
        let target = link.state == .idle || link.confirmed == entry
            ? nil : link.sent.firstIndex { $0.entry == entry && $0.reusable(for: track.id) }
        let (held, resolve) = (link.sent.count, castable(track))
        castLink?.loading = Task { [weak self] in
            // Paused it loads, as a jump would sound
            if let target, playing, let ids = await session.itemIDs(), ids.count == held, let self, !Task.isCancelled,
               self.isPlaying, self.castLink?.session === session,
               await session.jump(to: ids[target], from: self.castLink?.position ?? position) {
                if !Task.isCancelled { self.castLink?.loading = nil }
                return
            }
            var opening = reused
            if opening == nil {
                let resolved = await Result { try await resolve() }
                guard let self, !Task.isCancelled, castLink?.session === session else { return }
                switch resolved {
                case .success(let item): opening = CastLink.Sent(entry: entry, video: track.id, item: item)
                case .failure(let error):
                    castLink?.loading = nil
                    castLink?.expecting = nil
                    // So the last song doesn't play on under this one's name, sent ahead of any next load
                    Task { await session.setPlaying(false) }
                    if isBuffering { isBuffering = false }
                    playbackFailed(track.title, sentence(for: error))
                    return
                }
            }
            guard let self, let first = opening, !Task.isCancelled, castLink?.session === session else { return }
            let items = [first] + following
            castLink?.sent = items
            castLink?.spare = []
            // The play state and position now, so a pause or seek made while it resolved holds
            await session.load(items.map(\.item), from: castLink?.position ?? position, playing: isPlaying)
            if !Task.isCancelled { castLink?.loading = nil }
        }
    }

    func castSetPaused(_ paused: Bool) {
        guard let link = castLink else { return }
        // Nothing loaded, as after the queue ended there, so Play sends the song again
        if !paused, link.state == .idle, link.loading == nil, let track = queue.current.map({ withPickedVersion($0) }) {
            castStart(track, from: currentTime)
            return
        }
        castLink?.hold(at: link.now, paused ? .paused : .playing)
        if isPlaying != !paused { isPlaying = !paused }
        if casting?.connected == true {
            Task { await link.session.setPlaying(!paused) }
        } else {
            castLink?.wanted = !paused
        }
        nowPlaying?.setPlayback(playing: isPlaying, advancing: !paused, elapsed: link.now)
    }

    func castSeek(to seconds: Double) {
        guard let link = castLink else { return }
        let target = seekTarget(seconds)
        castLink?.hold(at: target, link.state)
        lastSeek = Seek(count: lastSeek.count + 1, to: target)
        // A pending load starts from the held position, as the session would drop the seek or give it to the song before
        if link.loading == nil {
            castLink?.seeked = (.now, target)
            Task { await link.session.seek(to: target) }
        }
        nowPlaying?.setPlayback(playing: isPlaying, advancing: link.state == .playing, elapsed: target)
    }

    /// `lost` when the device went rather than the user stopping it
    private func castEnded(lost: Bool) {
        casting = nil
        guard let link = castLink else { return }
        castLink = nil
        link.listening?.cancel()
        link.loading?.cancel()
        link.syncing?.cancel()
        let position = link.now
        if let id = queue.current?.id { playback.resume = (id, position) }
        playback.heldPosition = position
        if isPlaying { isPlaying = false }
        if isBuffering { isBuffering = false }
        lastSeek = Seek(count: lastSeek.count + 1, to: position)
        publishPlayback(at: position)
        if lost { say(String(localized: "Lost the Cast device, so the song is paused here.")) }
    }

    private func castUpdated(_ update: CastSession.Update) {
        switch update {
        case .volume(let volume):
            guard castLink?.volumeSetAt.map({ .now - $0 > Self.volumeSettle }) ?? true, casting?.volume != volume else { return }
            casting?.volume = volume
        case .media(let status):
            castMediaChanged(status)
        // Its items changed under the jump, so the song loads instead
        case .failed(jump: true):
            guard castLink?.loading == nil, castLink?.expecting != nil else { return }
            castReload()
        case .failed(jump: false):
            castFailed()
        }
    }

    /// Whether a status at `position` predates the receiver taking `seek`, another song's position is never stale
    static func holdsSeek(
        _ seek: (at: ContinuousClock.Instant, to: Double), at position: Double, otherSong: Bool, now: ContinuousClock.Instant = .now
    ) -> Bool {
        !otherSong && now - seek.at < seekSettle && abs(position - seek.to) > seekNear
    }

    private func castMediaChanged(_ status: CastMediaStatus) {
        guard let link = castLink, link.loading == nil else { return }
        let playing = link.sent.first { $0.item.isCurrent(in: status) }
        let failed = status.state == .idle && status.idleReason == .error
        let wasExpecting = link.expecting != nil
        if let expecting = link.expecting {
            // Late word on the song before, an error naming no song is the new one's
            guard playing?.entry == expecting || (failed && playing == nil) else { return }
            castLink?.expecting = nil
        }
        let previousPlaying = isPlaying
        let previousAdvancing = link.state == .playing
        let hadSeek = link.seeked != nil
        var position = status.position
        if var seek = link.seeked {
            // First word since joining again, and the TV isn't where the seek put it, so the drop lost it
            let lost = link.expecting == nil && link.confirmed == nil && playing?.entry == currentEntry
                && abs(position - link.now) > Self.seekNear
            // A seek made since the load is held by the session until this, the new song's first word, so it's sent only now
            if link.expecting != nil || lost {
                seek.at = .now
                // Where the bar has run on to since, so the TV isn't sent back by the time the drop took
                if lost { seek.to = seekTarget(link.now) }
                castLink?.seeked = seek
            }
            if lost {
                let target = seek.to
                Task { await link.session.seek(to: target) }
            }
            // Receivers name the item only when it changes, so a status naming none is about this song
            if Self.holdsSeek(seek, at: position, otherSong: playing.map { $0.entry != currentEntry } ?? false) {
                position = link.now
            } else {
                castLink?.seeked = nil
            }
        }
        castLink?.hold(at: position, status.state)
        if let playing { castLink?.confirmed = playing.entry }
        // The item changes as the receiver moves on by itself
        let entryChanged = playing.map { $0.entry != currentEntry } ?? false
        if let playing, entryChanged {
            // Idle means it ran out by itself, and an idle status's position is just 0
            followCast(to: playing.entry, at: status.position, leaving: link.state == .idle ? nil : link.now)
        }
        let buffering = status.state == .buffering
        if isBuffering != buffering { isBuffering = buffering }
        switch status.state {
        case .playing, .buffering:
            // Sounding, so earlier refusals no longer count towards the run that stops
            if status.state == .playing { playback.failures = 0 }
            if !isPlaying { isPlaying = true }
        case .paused:
            if isPlaying { isPlaying = false }
        case .idle:
            switch status.idleReason {
            case .finished where link.sent.last?.entry == currentEntry:
                endPlace()
                next(user: false)
                return
            case .error:
                castFailed()
                return
            case .cancelled:
                if isPlaying { isPlaying = false }
            // Between songs, or a load of Lily's own replaced it
            case .finished, .interrupted, nil:
                break
            }
        }
        let advancing = status.state == .playing
        if wasExpecting || nowPlaying?.published == nil || entryChanged || hadSeek || isPlaying != previousPlaying || advancing != previousAdvancing {
            nowPlaying?.setPlayback(playing: isPlaying, advancing: advancing, elapsed: position)
        } else if isPlaying {
            nowPlaying?.keep(elapsed: position, advancing: advancing)
        }
        castSync()
    }

    /// Once a song however many ways the receiver says it couldn't play it
    private func castFailed() {
        guard let link = castLink, link.loading == nil, let entry = currentEntry,
              let index = link.sent.firstIndex(where: { $0.entry == entry }), !link.sent[index].failed
        else { return }
        castLink?.sent[index].failed = true
        castLink?.expecting = nil
        if isBuffering { isBuffering = false }
        playbackFailed(current?.title ?? "", String(localized: "The Cast device couldn't play it."))
    }

    private var currentEntry: Int? { queue.currentIndex.map { queue.entries[$0].id } }

    /// Moves the phone's queue on to the entry the receiver plays, without a sound here
    private func followCast(to entry: Int, at position: Double, leaving left: Double?) {
        guard let index = queue.entries.firstIndex(where: { $0.id == entry }) else { return }
        // Left where it last got to, so a skip on the TV remote keeps the place and only a real end marks it heard
        endPlace(at: left)
        guard let track = queue.jump(to: index) else { return }
        let shown = withPickedVersion(track)
        playback.generation += 1
        playback.duration = shown.seconds
        present(shown, at: position)
    }

    /// The entries the receiver should hold past `at`, none on repeat one, as each play loads it again
    private func castWanted(after at: Int) -> [(entry: Int, track: Track)] {
        guard repeatMode != .one, let skipped = castLink?.skipped else { return [] }
        let entries = queue.entries.dropFirst(at + 1).lazy.filter { !skipped.contains($0.id) }.prefix(Self.castAhead)
        return Array(entries.map { (entry: $0.id, track: $0.item) })
    }

    /// Keeps the `castAhead` songs past the one playing on the receiver in line with the queue as either moves,
    /// while Lily is awake to send them, dropping what no longer follows, then sending what's missing
    func castSync() {
        guard let link = castLink, link.loading == nil, casting?.connected == true else { return }
        guard link.syncing == nil else {
            castLink?.resync = true
            return
        }
        guard let at = queue.currentIndex, let playing = link.sent.firstIndex(where: { $0.entry == queue.entries[at].id }) else { return }
        let held = link.sent[(playing + 1)...]
        if repeatMode == .one {
            if held.isEmpty { return }
        } else {
            var matched = 0
            var same = true
            for entry in queue.entries.dropFirst(at + 1) where !link.skipped.contains(entry.id) {
                let slot = playing + 1 + matched
                if slot >= link.sent.count || link.sent[slot].entry != entry.id || link.sent[slot].video != entry.item.id {
                    same = false
                    break
                }
                matched += 1
                if matched == Self.castAhead { break }
            }
            if same, held.count == matched { return }
        }
        let wanted = castWanted(after: at)
        let kept = zip(held, wanted).prefix { pair in pair.0.entry == pair.1.entry && pair.0.video == pair.1.track.id }.count
        let stale = held.dropFirst(kept)
        let missing = wanted.dropFirst(kept)
        guard !stale.isEmpty || !missing.isEmpty else { return }
        let pending: [CastPending] = missing.map { want in
            let track = withPickedVersion(want.track)
            // Songs moved within what's held come back without resolving again
            let reused = stale.last { $0.entry == want.entry && $0.reusable(for: track.id) }
            return CastPending(entry: want.entry, video: track.id, title: track.title, reused: reused, resolve: castable(track))
        }
        let (session, keep, dropping) = (link.session, playing + 1 + kept, !stale.isEmpty)
        castLink?.syncing = Task { [weak self] in
            var resolved: [Int: Result<CastItem, any Error>] = [:]
            await withTaskGroup(of: (Int, Result<CastItem, any Error>).self) { group in
                for (index, next) in pending.enumerated() where next.reused == nil {
                    group.addTask {
                        (index, await Result { try await next.resolve() })
                    }
                }
                for await (index, outcome) in group {
                    resolved[index] = outcome
                }
            }
            guard !Task.isCancelled else { return }
            var items: [CastLink.Sent] = []
            items.reserveCapacity(pending.count)
            do {
                guard let self, castLink?.session === session else { return }
                for (index, next) in pending.enumerated() {
                    if let reused = next.reused {
                        items.append(reused)
                        continue
                    }
                    switch resolved[index] {
                    case .success(let item):
                        items.append(CastLink.Sent(entry: next.entry, video: next.video, item: item))
                    case .failure(let error):
                        castLink?.skipped.insert(next.entry)
                        say(String(localized: "Skipped “\(next.title)” on the Cast device: \(sentence(for: error))"))
                    case nil:
                        break
                    }
                }
            }
            if dropping {
                // The receiver numbers its items itself
                let asked = await session.itemIDs()
                guard !Task.isCancelled, let self, castLink?.session === session, let count = castLink?.sent.count else { return }
                guard let ids = asked, ids.count == count else {
                    castLink?.syncing = nil
                    return castReload()
                }
                let removed = await session.remove(Array(ids[keep...]))
                guard !Task.isCancelled, castLink?.session === session else { return }
                guard removed else { return castSynced() }
                castLink?.sent.removeSubrange(keep...)
            }
            if !items.isEmpty {
                let appended = await session.append(items.map(\.item))
                guard !Task.isCancelled, let self, castLink?.session === session else { return }
                if appended { castLink?.sent += items }
                castSynced()
                return
            }
            guard !Task.isCancelled, let self, castLink?.session === session else { return }
            castSynced()
        }
    }

    private func castSynced() {
        castLink?.syncing = nil
        guard castLink?.resync == true else { return }
        castLink?.resync = false
        castSync()
    }

    /// Loads the receiver afresh from where it plays, as what it holds no longer matches what was sent
    private func castReload() {
        guard let track = queue.current.map({ withPickedVersion($0) }) else { return }
        castStart(track, from: currentTime, playing: isPlaying)
    }

    /// A fresh plain URL, as the receiver fetches it itself, the play cache and downloads are only on the phone
    private func castable(_ track: Track) -> @Sendable () async throws -> CastItem {
        let (chooser, quality, signedIn, own) = (chooser, streamQuality, signedIn, files.stream(for: track.id) != nil)
        return {
            // A private upload's URL never leaves for a receiver, as nothing proves what the receiver is
            guard !own, !track.isUpload else { throw Self.uncastable }
            // Free streams, as Premium's come by a path no receiver has been tried with
            let stream = try await chooser.resolve(
                videoId: track.id, wantPremium: false, signedIn: signedIn, quality: quality, counting: false, video: track.isVideo
            )
            guard let item = CastItem(track: track, stream: stream) else { throw Self.uncastable }
            return item
        }
    }
}
