import Foundation
import YTMCore

extension PlayerController {
    var syncingJam: Bool {
        jamGuest != nil || jam?.invite != nil
    }

    /// A guest with controls mustn't restart the host through a speaker after an unplug
    func noteJamPause(_ paused: Bool, user: Bool) {
        guard let jam else { return }
        if !jam.isHost {
            self.jam?.pausedHere = paused
        } else if paused && !user {
            jamLink?.requiresLocalResume = true
        } else if !paused {
            // Music back after a call counts too, or the next song would stay silent
            jamLink?.requiresLocalResume = false
        }
    }

    /// A guest whose host keeps the music to its own phone, this one only shows and controls it
    public var playsOnHost: Bool {
        guard let jam, !jam.isHost else { return false }
        // The queue can come before the roster that says so
        return jam.permissions.contains(.hostOnly) || jam.queue.contains { !$0.remoteID.isEmpty }
    }

    /// Nil unless `playsOnHost`. Not observed, so pull it as `currentTime` is.
    public var hostPosition: Double? {
        guard let jam, let state = jam.hostState, let now = jamLink?.session.relayNowMs else { return nil }
        return state.target(at: now, duration: Double(jam.entry?.durationS ?? 0))
    }

    var canReplaceQueue: Bool {
        guard jamGuest != nil else { return true }
        say(String(localized: "Leave the Jam to play something else"))
        return false
    }

    var canEditQueue: Bool {
        guard jamGuest != nil else { return true }
        say(String(localized: "The host controls the queue"))
        return false
    }

    func requestJamSongs(_ tracks: [Track], next: Bool) {
        guard let jam, jam.status == .connected else { return }
        guard jam.permissions.contains(.add) else {
            return say(String(localized: "The host has turned off song requests"))
        }
        guard tracks.count <= JamRoom.songsPerGuest else {
            return say(String(localized: "You can queue up to 5 songs at a time"))
        }
        guard tracks.allSatisfy({ $0.seedsRadio && $0.id.isYouTubeVideoID && !files.has($0.id) }) else {
            return say(String(localized: "Only songs can be added to a Jam"))
        }
        // The host puts each one right after the current song, so send Play next backwards. With none, the first plays
        let next = next && jam.entryID != nil
        for track in next ? tracks.reversed() : tracks {
            sendJam(.request(entryID: jam.entryID ?? 0, action: .add(videoID: track.id, next: next)))
        }
    }

    func requestJamControl(_ action: JamAction) {
        guard let jam, let id = jam.entryID, jam.status == .connected, !playsOnHost || jam.hostState != nil else { return }
        guard jam.permissions.contains(.control) else {
            return say(String(localized: "The host controls playback"))
        }
        switch action {
        case .next, .previous, .jump: jamGuest?.forgetPause()
        default: break
        }
        sendJam(.request(entryID: id, action: action))
    }

    /// Right after another song, either the current one or one still to come
    public func moveJamSong(_ entryID: UInt32, after anchor: UInt32) {
        requestJamEdit(.move(entryID: entryID, afterEntryID: anchor), of: entryID, after: anchor)
    }

    public func removeJamSong(_ entryID: UInt32) {
        requestJamEdit(.remove(entryID: entryID), of: entryID)
    }

    /// A host too old for these never allows editing, and would drop a guest who sent them
    private func requestJamEdit(_ action: JamAction, of target: UInt32, after anchor: UInt32? = nil) {
        guard jamGuest != nil, let jam, let id = jam.entryID, jam.status == .connected else { return }
        guard jam.permissions.contains(.edit) else {
            return say(String(localized: "The host controls the queue"))
        }
        let upcoming = jam.queue.drop { $0.entryID != id }.dropFirst().map(\.entryID)
        guard upcoming.contains(target), anchor.map({ $0 == id || upcoming.contains($0) }) ?? true else { return }
        sendJam(.request(entryID: id, action: action))
    }

    func requestJamJump(to index: Int) {
        guard let entries = jam?.queue, entries.indices.contains(index) else { return }
        requestJamControl(.jump(entryID: entries[index].entryID))
    }

    func requestJamSeek(to seconds: Double) {
        guard seconds.isFinite, let ms = UInt32(exactly: (min(86_400, max(0, seconds)) * 1000).rounded()) else { return }
        requestJamControl(.seek(ms: ms))
    }

    /// The Jam sheet always controls this phone, even when the player controls the whole room
    public func setJamPausedHere(_ paused: Bool) {
        guard let jamGuest else { return }
        pauseJamGuest(jamGuest, paused: paused, user: true, localOnly: true)
    }

    /// Pause has to stop this phone even if the host's never answers
    private func pauseUnlessAnswered(_ guest: JamGuest) {
        guard jamWantsSound, guest.unanswered == nil else { return }
        guest.unanswered = Task { [weak self, weak guest, patience = guest.patience] in
            try? await Task.sleep(for: patience)
            guard let self, let guest, !Task.isCancelled, jamGuest === guest else { return }
            guest.unanswered = nil
            guard jamWantsSound else { return }
            pauseJamGuest(guest, paused: true, user: true, localOnly: true)
        }
    }

    /// A local pause survives host changes, including a new song during a call
    func pauseJamGuest(_ guest: JamGuest, paused: Bool, user: Bool, localOnly: Bool = false) {
        guard let jam else { return }
        if playsOnHost {
            if user, !localOnly { requestJamControl(paused ? .pause : .play) }
            return
        }
        if !paused { guest.forgetPause() }
        let asksHost = user && !localOnly && jam.permissions.contains(.control) && jam.status == .connected
        if asksHost, !jam.pausedHere {
            if paused { pauseUnlessAnswered(guest) }
            return requestJamControl(paused ? .pause : .play)
        }
        if user || paused { forgetInterruptionResume() }
        guard paused != jam.pausedHere else { return }
        self.jam?.pausedHere = paused
        if paused {
            if isPlaying { setLocalPause(true, user: user) }
        } else {
            if user { wakeFromSleepFade() }
            guest.lastCorrection = nil
            guest.lastResume = nil
            // Paused in both places, so one press has to undo both
            if asksHost, guest.state?.playing == false { requestJamControl(.play) }
            if current == nil {
                startJamSong(guest)
            } else {
                alignJamPlayback(guest)
            }
        }
    }
}
