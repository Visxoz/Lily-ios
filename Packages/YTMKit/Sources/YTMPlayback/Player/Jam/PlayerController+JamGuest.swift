import Foundation
import YTMCore

extension PlayerController {
    /// The queue can move on before the host's playhead catches up with it.
    public var isLoadingJamSong: Bool {
        guard current == nil, let jam, !jam.isHost, jam.status == .connected else { return false }
        return !jam.pausedHere && !jam.sittingOut && jam.entryID != nil && !jam.queue.isEmpty
    }

    /// Only after an authenticated message, a relay welcome alone can't stop the user's music
    func beginJamGuest() {
        guard jamGuest == nil else { return }
        let saved = savePlayback()
        jamGuest = JamGuest(saved: saved, play: recorder.setAsidePlay())
        pendingPlay?.cancel()
        if let guess = prefetcher.guess { dropGuess(guess) }
        if awaitsInterruptionResume { jam?.pausedHere = true }
        takeOverQueue()
        audio.skipSilence = false
        clearJamSong()
        applySpeed()
    }

    func finishJamGuest() {
        guard let guest = jamGuest else { return }
        cancelJamAhead(guest)
        guest.cancelWork()
        stop()
        jamGuest = nil
        recorder.restore(guest.play)
        restorePlayback(guest.saved, resuming: false)
    }

    /// Let a song that's already started finish, nothing else should play until the host catches us up
    func waitForJamHost() {
        guard let guest = jamGuest else { return }
        cancelJamAhead(guest)
        guest.cancelWork()
        guest.state = nil
        guest.waiting = nil
        guest.revision = nil
        if jam?.hostState != nil { jam?.hostState = nil }
        if current != nil, !playback.started { clearJamSong() }
    }

    func receiveJamGuest(_ message: JamMessage) {
        guard let guest = jamGuest, jam?.status == .connected else { return }
        switch message {
        case .roster(let members, let permissions, let recipient):
            if jam?.localSlot != recipient { jam?.localSlot = recipient }
            if jam?.members != members { jam?.members = members }
            let wasOnHost = playsOnHost
            if jam?.permissions != permissions { jam?.permissions = permissions }
            settleJamHostOnly(guest, wasOnHost: wasOnHost)
        case .queue(let revision, let entries):
            guest.revision = revision
            let wasOnHost = playsOnHost
            if jam?.queue != entries { jam?.updateQueue(entries) }
            // The host may be playing alone, whose roster can come after this, or never if it's quickly turned off
            settleJamHostOnly(guest, wasOnHost: wasOnHost)
            if entries.isEmpty {
                cancelJamAhead(guest)
                guest.cancelWork()
                guest.state = nil
                guest.waiting = nil
                guest.entry = nil
                jam?.entryID = nil
                if jam?.hostState != nil { jam?.hostState = nil }
                jam?.sittingOut = false
                if current != nil { clearJamSong() }
                return
            }
            if entries.allSatisfy(\.videoID.isEmpty) { dropJamSong(guest) }
            if let waiting = guest.waiting, waiting.queueRev == revision { followJam(waiting, guest) }
        case .state(let state):
            followJam(state, guest)
        case .refused:
            if guest.notices.take(at: JamClock.ticks) {
                say(String(localized: "The host declined this request"))
            }
        case .knock, .request:
            break
        }
    }

    /// Ask YouTube once for missing covers. A busy host can't make us fetch a fresh list on every edit.
    public func loadJamArtwork() async {
        guard let guest = jamGuest, let jam, jam.status == .connected, !Task.isCancelled else { return }
        var seen = Set<String>()
        let now = JamClock.ticks
        let ids = jam.queue.compactMap { entry -> String? in
            let id = entry.songID
            guard !id.isEmpty, jam.tracks[id] == nil, seen.insert(id).inserted,
                  id != guest.aheadID, guest.lookup == nil || id != guest.entry?.videoID,
                  guest.artworkBudget.accept(at: now) else { return nil }
            return id
        }
        guard !ids.isEmpty, let tracks = try? await music.jamTracks(videoIds: ids),
              !Task.isCancelled, jamGuest === guest, var latest = self.jam, latest.status == .connected else { return }
        let wanted = Set(ids).intersection(latest.queue.map(\.songID))
        let blocked = settings.blocked
        for track in tracks where wanted.contains(track.id) && track.seedsRadio && !blocked.has(track) {
            latest.tracks[track.id] = track
        }
        if latest.tracks != self.jam?.tracks { self.jam = latest }
    }

    private func followJam(_ state: JamState, _ guest: JamGuest, predicted: Bool = false) {
        guard let now = jamLink?.session.relayNowMs, state.target(at: now, duration: 0) != nil else { return }
        if state.queueRev == guest.revision, jam?.queue.isEmpty == true { return }
        guard state.queueRev == guest.revision, let entries = jam?.queue,
              let entry = entries.first(where: { $0.entryID == state.entryID }) else {
            guest.waiting = state
            if guest.resync.take(at: JamClock.ticks) {
                sendJam(.request(entryID: state.entryID, action: .resync))
            }
            return
        }
        let newWindow = state.queueRev != guest.state?.queueRev
        guest.waiting = nil
        guest.state = state
        guest.predicted = predicted
        if playsOnHost, jam?.hostState != state { jam?.hostState = state }
        if guest.entry?.entryID == entry.entryID, guest.entry?.videoID == entry.videoID, guest.entry?.songID == entry.songID, !guest.ended {
            if current == nil { return startJamSong(guest) }
            alignJamPlayback(guest)
            if newWindow { prefetchNext() }
            return
        }
        // A pending look-up may already be this song's
        let ahead = guest.aheadID == entry.videoID ? guest.ahead : nil
        if ahead != nil {
            guest.ahead = nil
        } else {
            cancelJamAhead(guest)
        }
        guest.cancelWork()
        guest.ahead = ahead
        guest.aheadID = ahead == nil ? nil : entry.videoID
        guest.entry = entry
        guest.ended = false
        guest.fetchedAhead = false
        guest.ticks = 0
        guest.lastCorrection = nil
        if jam?.entryID != entry.entryID { jam?.entryID = entry.entryID }
        if jam?.sittingOut == true { jam?.sittingOut = false }
        if current != nil { clearJamSong() }
        if entry.songID.isEmpty, !playsOnHost { return sitOutJamSong() }
        startJamSong(guest)
    }

    /// Only a locally checked Track goes into the player, artwork, history and scrobbles
    func startJamSong(_ guest: JamGuest) {
        guard !playsOnHost, let id = guest.entry?.videoID, !id.isEmpty, guest.state != nil, guest.waiting == nil, !guest.ended, jam?.sittingOut == false,
              guest.lookup == nil, guest.retry == nil, jam?.status == .connected, jam?.pausedHere == false else { return }
        let wait = guest.starts.wait(at: JamClock.ticks)
        if wait > 0 {
            guest.retry = Task { [weak self, weak guest] in
                try? await Task.sleep(for: .milliseconds(wait))
                guard let self, let guest, !Task.isCancelled else { return }
                guest.retry = nil
                startJamSong(guest)
            }
            return
        }
        // A cached cover gives us local metadata, but the AI filter may still need a request.
        let cached = jam?.tracks[id]
        if let cached, !settings.value.blockAI {
            return finishJamLookup(cached, id: id, guest: guest)
        }
        guest.lookup = Task { [weak self, weak guest, music, settings, ahead = guest.ahead] in
            var found = await ahead?.value
            // One made ahead may have failed on a passing blip
            if found == nil, !Task.isCancelled {
                found = try? await Self.checkedJamTrack(id, cached: cached, music: music, settings: settings)
            }
            guard let self, let guest, !Task.isCancelled, jamGuest === guest else { return }
            finishJamLookup(found, id: id, guest: guest)
        }
    }

    private func finishJamLookup(_ found: Track?, id: String, guest: JamGuest) {
        guest.lookup = nil
        guest.cancelAhead()
        guard !playsOnHost, let entry = guest.entry, entry.videoID == id,
              jam?.queue.contains(where: { $0.entryID == entry.entryID && $0.videoID == id }) == true else { return }
        guard let track = found, Self.canPlayJamTrack(track, id: id, settings: settings) else { return sitOutJamSong() }
        if jam?.tracks[id] != track { jam?.tracks[id] = track }
        guard guest.waiting == nil, jam?.status == .connected, jam?.pausedHere == false,
              let now = jamLink?.session.relayNowMs,
              let target = guest.state?.target(at: now, duration: track.seconds) else { return }
        queue.set(items: [track], start: 0, shuffle: false)
        playback.resume = (id, target)
        guest.starts.started(at: JamClock.ticks)
        startCurrent()
    }

    func cancelJamAhead(_ guest: JamGuest) {
        guard let id = guest.aheadID else { return }
        guest.cancelAhead()
        prefetcher.takePending(id)?.cancel()
        cancelPrefetchNext()
        cancelPrefetchLyrics()
        queue.clearUpcoming()
    }

    /// Resolve at most one suggestion per song, even if a host keeps changing the window
    func prepareJamNext(_ guest: JamGuest) -> Bool {
        guard playback.started else { return false }
        let next = nextJamEntry(guest)
        if let ahead = guest.aheadID, ahead != next?.videoID { cancelJamAhead(guest) }
        guard isPlaying, mayPrefetchNext, jam?.status == .connected, let id = next?.videoID, !id.isEmpty else { return false }
        if queue.peekNext(repeat: .off)?.id == id { return true }
        guard !guest.fetchedAhead else { return false }
        guest.fetchedAhead = true
        guest.aheadID = id
        let task = Task { [music, settings, cached = jam?.tracks[id]] in
            try? await Self.checkedJamTrack(id, cached: cached, music: music, settings: settings)
        }
        guest.ahead = task
        guest.preparing = Task { [weak self, weak guest] in
            let result = await task.value
            guard let self, let guest, !Task.isCancelled, jamGuest === guest,
                  nextJamEntry(guest)?.videoID == id, let track = result, !settings.blocked.has(track) else { return }
            jam?.tracks[id] = track
            guard mayPrefetchNext, isPlaying, playback.started else { return }
            queue.append(contentsOf: [track])
            prefetchNext()
        }
        return false
    }

    private func nextJamEntry(_ guest: JamGuest) -> JamEntry? {
        guard let entries = jam?.queue, guest.waiting == nil, let state = guest.state, state.queueRev == guest.revision,
              let at = entries.firstIndex(where: { $0.entryID == guest.entry?.entryID }) else { return nil }
        return entries.dropFirst(at + 1).first
    }

    func jamSongEnded(_ guest: JamGuest) {
        guard jam?.status == .connected, !guest.predicted, jamWantsSound,
              let next = nextJamEntry(guest), let rev = guest.revision, let now = jamLink?.session.relayNowMs else {
            guest.ended = true
            return stop()
        }
        followJam(JamState(queueRev: rev, entryID: next.entryID, positionMs: 0, atRelayMs: now, playing: true), guest, predicted: true)
    }

    func filterJamPlayback(_ blocked: Blocked) {
        guard let guest = jamGuest else { return }
        if let tracks = jam?.tracks { jam?.tracks = tracks.filter { !blocked.has($0.value) } }
        // New blocks apply to the saved queue too, leaving the paused song in place
        let drop = guest.saved.queue.otherIndices { blocked.has($0.item) }
        if !drop.isEmpty { guest.saved.queue.removeMany(drop) }
        if let next = queue.peekNext(repeat: .off), blocked.has(next) { cancelJamAhead(guest) }
        if let current, blocked.has(current) { sitOutJamSong() }
    }

    func sitOutJamSong() {
        guard let guest = jamGuest else { return }
        dropJamSong(guest)
        if jam?.sittingOut == false { jam?.sittingOut = true }
    }

    /// Either the roster or the queue can be the first to say where the music plays
    private func settleJamHostOnly(_ guest: JamGuest, wasOnHost: Bool) {
        guard playsOnHost != wasOnHost else { return }
        jam?.hostState = wasOnHost ? nil : guest.state
        jam?.sittingOut = wasOnHost && guest.entry?.songID.isEmpty == true
        if !wasOnHost { leaveJamToHost(guest) }
    }

    /// Left paused when the host stops playing alone too, so no phone starts playing by surprise
    private func leaveJamToHost(_ guest: JamGuest) {
        if jam?.pausedHere == false { jam?.pausedHere = true }
        guest.forgetPause()
        forgetInterruptionResume()
        dropJamSong(guest)
    }

    private func dropJamSong(_ guest: JamGuest) {
        cancelJamAhead(guest)
        guest.cancelWork()
        if current != nil { clearJamSong() }
    }

    /// A song lost with the connection starts again from the playhead that follows
    func retrySatOutJamSong() {
        guard jam?.sittingOut == true else { return }
        jam?.sittingOut = false
        jamGuest?.entry = nil
    }

    private func clearJamSong() {
        stop()
        resetTrackState()
        playback.resume = nil
        playback.playRecorded = nil
        playback.duration = 0
        playback.heldPosition = 0
        if !queue.isEmpty { queue.set(items: [], start: 0, shuffle: false) }
        current = nil
        duration = 0
        resetRating(to: nil)
        nowPlaying?.clear()
    }

    var jamWantsSound: Bool {
        guard let jamGuest else { return jamLink?.requiresLocalResume != true }
        return jam?.pausedHere == false && jamGuest.state?.playing == true
    }

    /// Reuse the player's tick so a paused Jam needs no drift timer
    func checkJamDrift(_ guest: JamGuest) {
        guest.ticks += 1
        guard guest.ticks >= 10 else { return }
        guest.ticks = 0
        alignJamPlayback(guest)
    }

    func alignJamPlayback(_ guest: JamGuest) {
        guard guest.waiting == nil, !guest.ended, jam?.pausedHere == false, jam?.status == .connected,
              current?.id == guest.entry?.videoID, current != nil, !isStopped,
              let now = jamLink?.session.relayNowMs,
              let target = guest.state?.target(at: now, duration: playback.duration) else { return }
        if !jamWantsSound, isPlaying { setLocalPause(true, user: false) }
        if abs(currentTime - target) > 0.3 {
            let instant = ContinuousClock.now
            if let last = guest.lastCorrection, instant - last < .seconds(5) {
                alignJamPlayback(guest, at: last + .seconds(5))
            } else {
                guest.lastCorrection = instant
                move(to: target)
            }
        }
        guard jamWantsSound, !isPlaying else { return }
        // A host flicking between play and pause would keep this phone writing to disk
        let instant = ContinuousClock.now
        if let last = guest.lastResume, instant - last < .seconds(2) {
            // Sooner than any seek already waiting, which is booked again then
            guest.correction?.cancel()
            guest.correction = nil
            return alignJamPlayback(guest, at: last + .seconds(2))
        }
        guest.lastResume = instant
        setLocalPause(false, user: false)
    }

    /// While paused, no tick would pick up the host's final change
    private func alignJamPlayback(_ guest: JamGuest, at time: ContinuousClock.Instant) {
        guard guest.correction == nil else { return }
        guest.correction = Task { [weak self, weak guest] in
            try? await Task.sleep(until: time)
            guard let self, let guest, !Task.isCancelled else { return }
            guest.correction = nil
            alignJamPlayback(guest)
        }
    }
}
