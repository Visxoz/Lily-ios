import Foundation
import os
import YTMAudio
import YTMCore

extension PlayerController {
    /// Opening a song again after its connection dropped, each try waiting `reopenAfter` longer than the last.
    static let maxReopens = 3
    static let reopenAfter = Duration.seconds(5)
    /// An output iOS refused is tried every `reopenOutputAfter` for about half a minute
    static let maxOutputReopens = 30
    static let reopenOutputAfter = Duration.seconds(1)

    /// A music video YouTube refused online gives way to its song, never a video so no swap leads back, nor kept as a pick
    func songVersion(ofRefused video: Track, _ error: any Error) async -> Track? {
        guard jamGuest == nil else { return nil }
        guard video.isVideo, (error as? YTMError)?.kind == .unavailable, downloads.online != false, !isPickedVersion(video.id) else { return nil }
        // The lookup made ahead for this video may still be out, and its answer is the one wanted
        if versionLookupID == video.id { await versionLookup?.value }
        // Once each, as a lookup done is remembered, a song or none
        if songVersions.beginLookup(video.id) {
            let music = music
            let result = await Result { try await music.songVersion(of: video) }
            if case .success(let song) = result, !Task.isCancelled {
                songVersions.found(song, for: video.id)
                saveSongVersionsSoon()
            } else {
                songVersions.cancelLookup(video.id)
            }
        }
        return songVersion(for: video.id).flatMap { $0.isVideo ? nil : $0 }
    }

    /// Retries a few times, then stops so Play or the network's return carries on; a lossless copy's host that
    /// stopped answering while the phone is online gives way to YouTube's stream at once
    func connectionLost() {
        // Most likely the phone's own blip, so no rest at once, though three running do
        if downloads.online != false, losslessFailed(.cutOff) { return }
        if jamGuest != nil { return sitOutJamSong() }
        guard let id = queue.current?.id else { return }
        Logger.playback.warning("lost the connection")
        // Resolved afresh, as on Windows, which offline fails at once rather than riding out another minute.
        prefetcher.remove(id)
        if isPlayingStorySoundtrack {
            stop()
            return
        }
        if reopen(id, wait: { Self.reopenAfter * $0 }, maxTries: Self.maxReopens, trying: "Lost the connection; trying again",
                  gaveUp: "Lost the connection. Press play to carry on."), playback.carriedOn != id {
            carryOnWhenOnline()
        }
    }

    /// iOS may refuse the output after a call, not the song's fault so its stream is kept
    func outputFailed() {
        if jamGuest != nil { return sitOutJamSong() }
        guard let id = queue.current?.id else { return }
        Logger.playback.warning("the audio output couldn't start")
        reopen(id, wait: { _ in Self.reopenOutputAfter }, maxTries: Self.maxOutputReopens, trying: nil,
               gaveUp: "The audio output couldn't start. Press play to carry on.")
    }

    /// `wait` takes the try's number, true if it gave up while playing
    @discardableResult
    private func reopen(
        _ id: String, wait: (Int) -> Duration, maxTries: Int, trying: LocalizedStringResource?, gaveUp: LocalizedStringResource
    ) -> Bool {
        let tries = playback.reopenTry(id, position: currentTime)
        playback.started = false
        playback.heldPosition = resumePosition()
        guard isPlaying, tries <= maxTries else {
            let playing = isPlaying
            if tries > maxTries, !isPlayingStorySoundtrack { say(String(localized: gaveUp)) }
            stop()
            return playing
        }
        if tries == 1, let trying, !isPlayingStorySoundtrack { say(String(localized: trying)) }
        playback.loading = true
        playback.itemID = nil
        updateBuffering()
        publishPlayback()
        let generation = playback.generation
        reopenWait?.cancel()
        let due = ContinuousClock.now + wait(tries)
        reopenWait = Task { [weak self] in
            try? await Task.sleep(until: due)
            // A late event may have sent it after the song played on.
            guard let self, !Task.isCancelled, playback.generation == generation, !playback.started, playback.reopen != nil
            else { return }
            if !isPlaying {
                // Play then opens it.
                playback.loading = false
                updateBuffering()
            } else if due.overslept {
                stop()
            } else {
                startCurrent()
            }
        }
        return false
    }

    /// A Premium stream or a downloaded file retries once on the free stream without counting a second play, else the next song plays until a few in a row fail
    /// fromCopy, set when the engine failed to play a stream, drops its kept copy, and a copy that failed streams once
    func playbackFailed(_ title: String, _ message: String, fromCopy: Bool? = nil, failure: AudioFailure? = nil) {
        Logger.playback.warning("playback failed: \(message, privacy: .public)")
        if let id = queue.current?.id { prefetcher.remove(id) }
        if losslessFailed(Self.losslessOutcome(of: failure, expiry: stream?.losslessExpiry), fromCopy: fromCopy) { return }
        if let fromCopy, let id = queue.current?.id, let stream {
            dropCopy(of: stream, id)
            if fromCopy {
                Logger.playback.warning("\(id, privacy: .private): its kept copy failed to play, streaming it instead")
                restartCurrent()
                return
            }
        }
        if let id = queue.current?.id, playback.currentPremium || stream?.url.isFileURL == true, playback.forceFree != id {
            if playback.currentPremium {
                // Only a failed Premium stream implies other cached Premium URLs may be broken, not a damaged local file
                Task { [music] in await music.suspectPremiumPlayer() }
                prefetcher.clear()
            }
            playback.currentPremium = false
            playback.forceFree = id
            Logger.premium.info("\(id, privacy: .private): stream failed to play (\(message, privacy: .public)), retrying the free stream")
            restartCurrent()
            return
        }
        if jamGuest != nil { return sitOutJamSong() }
        playback.failures += 1
        // Moving on would start the next song, so Play tries this one again instead
        guard isPlaying else { return stopInPlace() }
        if isPlayingStorySoundtrack {
            // Temporary Replay soundtrack skips bad tracks silently and stops quietly once every candidate fails
            if playback.failures < queue.count, queue.peekNext(repeat: .all) != nil {
                next(user: true)
            } else {
                stop()
            }
            return
        }
        // Offline, YouTube Music skips songs with no copy on the phone without a word, through the whole queue.
        let offline = downloads.online == false
        // A Cast device can't play the phone's own files
        if offline, castLink == nil { return skipOffline() }
        if !offline { say(String(localized: "Couldn't play “\(title)”: \(message)")) }
        if playback.failures < (offline ? queue.count : Self.maxConsecutiveFailures), queue.peekNext(repeat: repeatMode) != nil {
            next(user: true)
        } else if offline {
            stopOffline()
        } else {
            stop()
        }
    }

    /// Straight to the next song on the phone or in the play cache, `failures` still bounds it, as that song may fail too
    private func skipOffline() {
        guard playback.failures < queue.count, let at = queue.currentIndex else { return stopOffline() }
        var ahead: [(entry: Int, id: String)] = []
        var seen = Set<String>()
        var found: Int?
        func inspect(_ slice: ArraySlice<Queue<Track>.Entry>) -> Bool {
            for entry in slice {
                let id = entry.item.id
                // As `withPickedVersion` will, which offline keeps the original only should it alone be on the phone
                let pick = versionPicks?.version(of: id)?.id ?? id
                if localStream(pick) != nil || (pick != id && localStream(id) != nil) {
                    found = entry.id
                    return true
                }
                if pick != playback.forceFree, seen.insert(pick).inserted {
                    ahead.append((entry.id, pick))
                }
            }
            return false
        }
        // As `nextIndex(user: true)`, which wraps unless repeat is off
        if !inspect(queue.entries[(at + 1)...]), repeatMode != .off {
            _ = inspect(queue.entries[..<at])
        }
        guard !ahead.isEmpty else { return land(on: found) }
        let (audio, generation, lossless) = (audio, playback.generation, settings.value.lossless)
        resolving = Task { [weak self, ahead, found] in
            let hit = await Self.firstCachedEntry(in: ahead, audio: audio, lossless: lossless) ?? found
            guard let self, !Task.isCancelled, playback.generation == generation else { return }
            land(on: hit)
        }
    }

    /// Not `jump(to:)`, which would forget the failures that bound the skip
    private func land(on entry: Int?) {
        guard let entry else { return stopOffline() }
        // Taken out meanwhile, so the queue is looked through again
        guard let index = queue.entries.firstIndex(where: { $0.id == entry }) else { return skipOffline() }
        queue.jump(to: index)
        flushPendingRadio()
        startCurrent(playing: isPlaying)
    }

    private func stopOffline() {
        stop()
        say(String(localized: "You're offline, and nothing else in the queue is downloaded."))
    }

    /// The system's media services restarted, taking the audio graph with them. The position is read first, as the
    /// rebuild stops the sound.
    func mediaServicesReset() {
        let position = currentTime
        audio.rebuild()
        if !isStopped { restartCurrent(from: position) }
    }
}
