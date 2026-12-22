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
        guard tracks.count <= 5 else {
            return say(String(localized: "You can queue up to 5 songs at a time"))
        }
        guard tracks.allSatisfy({ $0.seedsRadio && $0.id.utf8.count == 11 && $0.id.isYouTubeIDText && !files.has($0.id) }) else {
            return say(String(localized: "Only songs can be added to a Jam"))
        }
        // The host puts each one right after the current song, so send Play next backwards. With none, the first plays
        let next = next && jam.entryID != nil
        for track in next ? tracks.reversed() : tracks {
            sendJam(.request(entryID: jam.entryID ?? 0, action: .add(videoID: track.id, next: next)))
        }
    }

    func requestJamControl(_ action: JamAction) {
        guard let jam, let id = jam.entryID, jam.status == .connected else { return }
        guard jam.permissions.contains(.control) else {
            return say(String(localized: "The host controls playback"))
        }
        switch action {
        case .next, .previous, .jump: jamGuest?.forgetPause()
        default: break
        }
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
