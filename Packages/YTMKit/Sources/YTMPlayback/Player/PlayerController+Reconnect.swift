import Foundation

extension PlayerController {
    /// How long a song stopped on a lost connection waits for the network before it's left to Play
    static let carryOnWithin = Duration.seconds(10 * 60)

    /// Carries on a song stopped on a lost connection once the network is back, once for the song, while nothing has
    /// happened to it and the app is on screen, giving up if iOS suspended the app, which mustn't then play by itself
    func carryOnWhenOnline() {
        guard let id = queue.current?.id else { return }
        let generation = playback.generation
        let before = network
        let end = ContinuousClock.now + Self.carryOnWithin
        // In the reopen's place, so Play, a pick or a stop ends it
        reopenWait = Task { [weak self] in
            var last = before
            while ContinuousClock.now < end {
                let due = ContinuousClock.now + Self.reopenAfter
                // Well within what `overslept` allows
                try? await Task.sleep(until: due, tolerance: .milliseconds(500))
                guard !Task.isCancelled, !due.overslept, let self, downloads.lyrics.onScreen,
                      stoppedOnDrop(of: id, generation: generation) else { return }
                let now = network
                if Self.isBack(now, after: last) { return carryOn() }
                last = now
            }
        }
    }

    /// Nil offline, else whether metered, so a move between networks such as dead Wi-Fi to mobile data shows too
    private var network: Bool? { downloads.online == true ? downloads.metered : nil }

    /// Online and changed since last seen, as still being on the network the song stopped on says nothing
    static func isBack(_ network: Bool?, after last: Bool?) -> Bool {
        network != nil && network != last
    }

    /// A pause, timed or not, the playing device going away or a call leave it to Play
    func forgetCarryOn() {
        // Marked while still being reopened too, so giving up later doesn't wait for the network either
        playback.carriedOn = playback.reopen?.id
        if isStopped { reopenWait?.cancel() }
    }

    func stoppedOnDrop(of id: String, generation: UInt64) -> Bool {
        playback.generation == generation && isStopped && queue.current?.id == id && playback.reopening(id)
    }

    /// Plays with a full run of tries now the network's back, a drop before it sounds stopping it for good
    func carryOn() {
        guard let id = playback.reopen?.id else { return }
        playback.reopen?.tries = 0
        say(String(localized: "Back online; carrying on"))
        setPaused(false)
        if playback.reopening(id) { playback.carriedOn = id }
    }
}
