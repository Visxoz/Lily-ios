import Foundation
import os
import YTMAudio
import YTMCore

extension Downloads {
    func start(_ track: Track) {
        serial += 1
        let serial = serial
        setProgress(DownloadProgress(), for: track.id)
        let (music, chooser, audio, quality, folder, playAudio, adoptCached) = (
            music, chooser, audio, settings.value.downloadQuality, store.downloads, playAudio, adoptCached
        )
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.progressed(track.id, serial, fraction) }
        }
        let task = Task { [weak self] in
            let result = await Result { () async throws -> (stream: ResolvedStream, adopted: Bool) in
                let signedIn = await music.isSignedIn
                let wantPremium = signedIn && quality == .high && !track.isVideo
                let premiumCopy = wantPremium && (track.isUpload || chooser.status != .notPremium)
                // Adopt a complete play-cache copy before calling `/player` so replays save both metadata and audio bytes
                let copies = await PlayerController.cachedStreams(track.id, in: playAudio)
                if var kept = copies.first(where: { $0.asked.map { PlayerController.serves($0, quality: quality, premiumPath: premiumCopy) } == true }) {
                    try Task.checkCancellation()
                    let key = DownloadedSong.key(videoId: track.id, itag: kept.itag)
                    let adopted = if let adoptCached {
                        await adoptCached(key, kept.contentLength)
                    } else {
                        await audio.adoptPlayCache(cacheKey: key, contentLength: kept.contentLength)
                    }
                    if adopted {
                        try Task.checkCancellation()
                        kept.url = audio.file(for: key)
                        kept.headers = [:]
                        kept.sabr = nil
                        return (kept, true)
                    }
                }
                var stream = try await chooser.resolve(
                    videoId: track.id, wantPremium: wantPremium, signedIn: signedIn, quality: quality,
                    upload: track.isUpload, counting: false, video: track.isVideo, softSkip: true, wantTracking: false
                )
                let item = try PlayerController.audioItem(
                    id: track.id, videoId: track.id, upload: track.isUpload, stream: stream, chooser: chooser, quality: quality, signedIn: signedIn,
                    local: false
                )
                // Started after resolve succeeds so failed resolves don't fetch covers, alongside audio so the slot frees sooner
                let artwork = track.thumbnail.map { art in Task { await ImagePipeline.shared.keep(art, in: folder) } }
                defer { artwork?.cancel() }
                try await audio.download(item, progress: report)
                await artwork?.value
                try Task.checkCancellation()
                // Saved without the signed URL, the client's headers or SABR's, which the file never needs.
                stream.url = audio.file(for: item.cacheKey)
                stream.headers = [:]
                stream.sabr = nil
                return (stream, false)
            }
            self?.finished(track, serial, result)
        }
        active[track.id] = (serial, task)
    }

    private func progressed(_ id: String, _ serial: Int, _ fraction: Double) {
        // Read, not written through the map, so the step reaches only the box's own observers.
        guard active[id]?.serial == serial, let box = progressStorage[id] else { return }
        box.fraction = fraction
    }

    private func finished(_ track: Track, _ serial: Int, _ result: Result<(stream: ResolvedStream, adopted: Bool), any Error>) {
        // Cancelled, its part now held even if the song was removed meanwhile
        guard active[track.id]?.serial == serial else { return dropParts() }
        active[track.id] = nil
        setProgress(nil, for: track.id)
        switch result {
        case .success(let outcome):
            recordDownloadedSong(DownloadedSong(track: track.unrated, stream: outcome.stream, added: .now), for: track.id)
            // Adopted copies free their download slot right away, queueing their cover through the tracked artwork path
            if outcome.adopted, wantedIDs.contains(track.id), let art = track.thumbnail {
                collectionArtworkDue.insert(art)
            }
            saveRecentSoon()
            // Kept with the download, so it skips offline too
            lyrics.player?.fetchSegments(for: track)
        case .failure(AudioFailure.storage):
            if !outOfRoom { toasts.yield(String(localized: "There's no room to download more songs. Free some space and try again.")) }
            outOfRoom = true
        case .failure(is CancellationError):
            nextWantedIndex = 0
        case .failure(let error) where Self.isNetwork(error):
            // Not the song's fault, so it isn't marked failed, everything waits for the network.
            rest()
        case .failure(let error):
            let reason = (error as? AudioFailure)?.message ?? sentence(for: error)
            Logger.playback.info("\(track.id, privacy: .private): download failed: \(reason, privacy: .public)")
            setFailure(Self.shortReason(for: error), for: track.id)
            // The server answered without it, so not retried, yet the queue rests a minute against throttling
            if error as? AudioFailure == .download || (error as? YTMError)?.kind == .unplayable { rest() }
        }
        reconcile()
        // A song missing from the index has its file deleted at the next launch.
        if active.isEmpty { saveIfPending() }
    }

    func recordDownloadedSong(_ song: DownloadedSong, for id: String) {
        let replaced = indexStorage.songs.updateValue(song, forKey: id) != nil
        recent.songs[id] = song
        if replaced || listing?.record(song) == false { listing = nil }
        if !wantedIDs.contains(id) { needsPruning = true }
        revision += 1
        songSlots.notify(id)
    }

    func setProgress(_ box: DownloadProgress?, for id: String) {
        guard progressStorage[id] != nil || box != nil else { return }
        progressStorage[id] = box
        progressRevision += 1
        songSlots.notify(id)
    }

    private func setFailure(_ reason: String, for id: String) {
        guard failedStorage[id] != reason else { return }
        failedStorage[id] = reason
        revision += 1
        songSlots.notify(id)
    }
}
