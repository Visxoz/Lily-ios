import AVFoundation
import Observation
import YTMAudio
import YTMCore

/// Settings changes take effect as made: normalisation within the few seconds the engine has scheduled, quality,
/// crossfade and Automix from the next song queued, speed and the cache's cap at once.
extension PlayerController {
    public func toggleMute() {
        if storySoundtrackMuteOverride != nil { storySoundtrackMuteOverride = nil }
        settings.value.muted.toggle()
        apply(settings.value)
    }

    public func cycleShuffle() {
        let next: ShuffleMode = switch settings.value.shuffle {
        case .off: .on
        case .on: .smart
        case .smart: .off
        }
        setShuffle(next)
    }

    public func setShuffle(_ mode: ShuffleMode) {
        guard canEditQueue else { return }
        settings.value.shuffle = mode
        apply(settings.value)
    }

    public func cycleRepeat() {
        let next: RepeatMode = switch settings.value.repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
        setRepeat(next)
    }

    public func setRepeat(_ mode: RepeatMode) {
        guard canEditQueue else { return }
        settings.value.repeatMode = mode
        apply(settings.value)
    }

    /// Plays go to the account's YouTube history, and their watch time with them.
    var reportsToYouTube: Bool {
        signedIn && settings.value.youtubeHistory && !settings.value.historyPaused && jamGuest == nil && !guestAddedSong
    }

    /// Call after signing in or out. Dropping the saved Home, the old account's, is the caller's job.
    public func accountDidChange() async {
        leaveJam()
        // Hands the user's queue back paused, so a quiet sign-out can't lose it or start it under Replay
        endStorySoundtrack(resuming: false)
        recorder.forgetWatch()
        // The old account's, which the app sends before switching
        heldUnlikes.removeAll()
        settings.clearRatings()
        forgetListedRatings()
        // Drops the old account's lookup too, so it can't refill the map
        resetRating(to: nil)
        premiumStatus = .unknown
        settings.value.premiumAccount = false
        settings.value.noPremium = false
        signedIn = await music.isSignedIn
        account = await music.accountID
        showKeptRatings()
        // Once the account is known, so an earlier resolve's refusal isn't kept
        chooser.reset()
        discardStreams()
        autoplayTriedGeneration = nil
        exhaustedAutoplaySeed = nil
        preparePremium()
        loadRating()
    }

    /// Kept songs still carry the likes and dislikes the old account's lists gave them
    private func forgetListedRatings() {
        smart.reset()
        if queue.items.contains(where: { $0.rating != .none }) { queue.rewrite(\.unrated) }
        if let current, current.rating != .none { self.current = current.unrated }
    }

    /// Mobile data's on a metered network, Wi-Fi's otherwise
    var streamQuality: AudioQuality { settings.value.quality(metered: downloads.metered) }

    /// A lossless stream may play: off mobile data and Low Data Mode, as a FLAC is several times a stream's size
    var losslessAllowed: Bool { settings.value.lossless && !downloads.metered && !downloads.constrained && !downloads.cellular }

    /// Monochrome asked only once the network's known, so not before the first report says it's unmetered
    var losslessWanted: Bool { losslessAllowed && downloads.online == true }

    /// Why Monochrome isn't asked with Lossless on, nil with it off or on the free retry, which keeps the last word
    func losslessSkipped(guess: Bool) -> Monochrome.Outcome? {
        guard settings.value.lossless else { return nil }
        if guess { return .guess }
        if !losslessAllowed { return .metered }
        // Unknown at launch, which says nothing yet
        return downloads.online == false ? .offline : nil
    }

    func followSettings() {
        let (settings, downloads) = (settings, downloads)
        // Songs readied without a session are asked again once one lands, and lossless ones let go as a rest begins
        Monochrome.whenStreamsStale { [weak self] onlyLossless in
            Task { @MainActor in
                guard let self else { return }
                // A rest lets lossless streams go even offline, so none is kept ahead for when it's back
                if onlyLossless { self.dropLosslessAhead() } else if self.losslessWanted { self.discardStreams() }
            }
        }
        listening.append(Task { [weak self] in
            for await value in Observations({ settings.value }) {
                self?.apply(value)
            }
        })
        listening.append(Task { [weak self] in
            var barred = false
            for await _ in Observations({ (downloads.metered, downloads.online, downloads.constrained, downloads.cellular) }) {
                guard let self else { return }
                followQuality()
                followPrefetchPolicy()
                watchLossless()
                // A load that failed offline is asked again, leaving deferred starts to first sound
                if showsLyrics, deferredStart?.wantsLyrics != true { loadLyrics() }
                runDeferredMarkers()
                sendKeptRatings()
                runDeferredRating()
                let lifted = barred && mayPrefetchNext && playback.started
                barred = !mayFetchAhead
                if lifted { prefetchNext() } else { prefetchSung() }
                await recorder.followNetwork(online: downloads.online, constrained: downloads.constrained)
            }
        })
    }

    /// Drops streams ahead at another quality or with Lossless switched, sparing the playing song
    @discardableResult func followQuality() -> Bool {
        let (quality, lossless) = (streamQuality, losslessAllowed)
        guard quality != qualityInForce || lossless != losslessInForce else { return false }
        (qualityInForce, losslessInForce) = (quality, lossless)
        discardStreams()
        // A lossless song playing moves to YouTube too, so it never carries on with Lossless off or onto mobile data
        if !lossless, stream?.isLossless == true, !isStopped {
            // A paused guest's song has to stay loaded for the host's play
            if isPlaying || jamGuest != nil { restartCurrent() } else { stopInPlace() }
        }
        preparePremium()
        return true
    }

    /// Lossless streams kept or queued go, YouTube's and the playing song's stay, so a hand-over near the end survives
    func dropLosslessAhead() {
        prefetcher.dropLossless()
        guard gapless.queued?.prefetched.stream.isLossless == true else { return }
        gapless.forget()
        clearEngineNext()
        queueWhileStalled()
    }

    /// The engine may already have a stream from the old account or quality
    private func discardStreams() {
        queueing?.cancel()
        prefetcher.clear()
        gapless.forget()
        clearEngineNext()
        queueWhileStalled()
    }

    /// Does only what changed since the settings last applied.
    func apply(_ new: Settings) {
        let old = applied
        if let old, old == new { return }
        applied = new
        let muted = storySoundtrackMuteOverride ?? new.muted
        if audio.isMuted != muted { audio.isMuted = muted }
        let level = Self.level(new.normalise)
        if audio.normalise != level { audio.normalise = level }
        let crossfeed = Self.crossfeed(new.crossfeed)
        if audio.crossfeed != crossfeed { audio.crossfeed = crossfeed }
        if audio.widen != new.widen { audio.widen = new.widen }
        if audio.mono != new.mono { audio.mono = new.mono }
        if audio.balance != new.balance { audio.balance = new.balance }
        let reverb = Self.reverb(new.reverb)
        if audio.reverb != reverb { audio.reverb = reverb }
        if audio.reverbMix != new.reverbMix { audio.reverbMix = new.reverbMix }
        if audio.pauseOnUnplug != new.pauseOnUnplug { audio.pauseOnUnplug = new.pauseOnUnplug }
        if !syncingJam, audio.skipSilence != new.skipSilence { audio.skipSilence = new.skipSilence }
        if audio.cacheLimitBytes != new.audioCacheBytes { audio.cacheLimitBytes = new.audioCacheBytes }
        // Only a change, an item loading takes its own as it plays
        if old?.speed != new.speed || old?.keepsPitch != new.keepsPitch { applySpeed() }
        if old?.equaliserEnabled != new.equaliserEnabled || old?.equaliserGains != new.equaliserGains
            || old?.headphoneProfiles != new.headphoneProfiles {
            audio.equaliser = new.equaliser(on: output?.uid)
        }
        if old?.pauseAtZeroVolume != new.pauseAtZeroVolume { watchVolume(new.pauseAtZeroVolume) }
        if old?.automix != new.automix {
            followAutomixModels()
            Task { await loadAutomix() }
        }
        if old?.lossless != new.lossless {
            Monochrome.allow(new.lossless)
            // Lossless copies can't play with it off, so they free the play cache's share
            if old != nil, !new.lossless { audio.removeLosslessCopies() }
        }
        guard let old else {
            (qualityInForce, losslessInForce) = (streamQuality, losslessAllowed)
            nowPlaying?.showModes(of: new)
            loadAutomixModels()
            return
        }
        downloads.settingsChanged(from: old, to: new)
        // A song not yet played only shows what is on the phone, as at restore.
        if old.animatedArt != new.animatedArt, let current, !isPlayingStorySoundtrack {
            nowPlaying?.showMotion(of: current, animatedArt, fetching: !isStopped)
        }
        if (old.quality != .high && new.quality == .high) || (old.meteredQuality != .high && new.meteredQuality == .high) {
            chooser.resetRecheck()
        }
        if jamGuest == nil, old.shuffle != new.shuffle {
            if new.shuffle != .smart {
                smartShuffleTask?.cancel()
                smartShuffleTask = nil
                queue.removeRecommended()
                smart.reset()
            }
            queue.setShuffle(new.shuffle != .off)
        }
        if old.shuffle != new.shuffle || old.repeatMode != new.repeatMode {
            queueEdited()
            nowPlaying?.showModes(of: new)
        }
        if old.blockedArtists != new.blockedArtists || old.blockedSongs != new.blockedSongs {
            // Only those just blocked, so a song chosen by one blocked before stays.
            let added = Blocked(
                artists: new.blockedArtists.filter { !old.blockedArtists.contains(where: $0.matches) },
                songs: new.blockedSongIDs.subtracting(old.blockedSongIDs)
            )
            if !added.isEmpty { leaveOutBlocked(added) }
        }
        // Only those no longer spared and still listed, the playing song kept as the list keeps it
        if old.sparedArtists != new.sparedArtists, let listed = settings.listed {
            let unspared = old.sparedArtists.filter { listed.has($0.name) && !new.sparedArtists.contains(where: $0.matches) }
            if !unspared.isEmpty { leaveOut(Blocked(artists: unspared)) }
        }
        if old.blockAI != new.blockAI { blockAIChanged(to: new.blockAI) }
        if old.explicitFilter == .off, new.explicitFilter != .off { leaveOut(Blocked(explicit: true)) }
        if !old.skipDisliked, new.skipDisliked { leaveOut(Blocked(disliked: settings.ratings)) }
        if !followQuality(), old.transition() != new.transition() {
            // A song queued, or being queued, with the old setting is queued again.
            dropQueuedNext()
            queueWhileStalled()
        }
        if old.transition() != new.transition() { prefetchSung() }
        if old.skipSegments != new.skipSegments {
            showSegments()
            if let current { fetchSegments(for: current) }
        }
        // The lines shown carry both forms, so they swap with no fetch
        if old.fillCensoredLyrics != new.fillCensoredLyrics, case .loaded(let shown) = lyrics {
            lyrics = .loaded(shown.filling(new.fillCensoredLyrics))
        }
    }

    /// Reaches the engine only with a correction saved
    func outputChanged(to new: OutputDevice?) {
        guard new != output else { return }
        output = new
        if let applied, !applied.headphoneProfiles.isEmpty { audio.equaliser = applied.equaliser(on: new?.uid) }
    }

    /// The engine's gain on top of the loudness correction: Quiet's 0.5 is 6 dB under Normal before the boost cap.
    private static func level(_ normalise: Normalise) -> Float? {
        switch normalise {
        case .off: nil
        case .quiet: 0.5
        case .normal: 1
        }
    }

    /// G, the feed's share of a side's lows, 9.5, 4.5 (bs2b's default) and 3 dB under the direct side's.
    private static func crossfeed(_ crossfeed: Crossfeed) -> Float {
        switch crossfeed {
        case .off: 0
        case .light: 0.250_9
        case .medium: 0.373_3
        case .strong: 0.414_5
        }
    }

    private static func reverb(_ reverb: Reverb) -> AVAudioUnitReverbPreset? {
        switch reverb {
        case .off: nil
        case .room: .mediumRoom
        case .hall: .mediumHall
        case .cathedral: .cathedral
        }
    }

    /// Prepares the Premium player script ahead, skipped for accounts known to lack Premium
    func preparePremium() {
        deferredPremium = false
        guard signedIn, streamQuality == .high, !settings.value.noPremium, chooser.status != .notPremium else { return }
        guard mayFetchAhead else {
            deferredPremium = true
            return
        }
        let music = music
        Task { await music.preparePremium() }
    }
}
