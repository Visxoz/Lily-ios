import Foundation
import Observation

extension PlayerController {
    /// How long a dropped song waits for the network before it's left to Play
    private static let carryOnWithin = Duration.seconds(10 * 60)

    /// Once per song and only on screen, as a suspended app mustn't play by itself
    func carryOnWhenOnline() {
        guard downloads.lyrics.onScreen, let id = queue.current?.id else { return }
        let generation = playback.generation
        let downloads = downloads
        let before = downloads.playbackNetwork
        let end = ContinuousClock.now + Self.carryOnWithin
        // Downloads already hears when the route changes, no need to wake every five seconds
        reopenWait = Task { [weak self] in
            var last = before
            for await now in Observations({ downloads.playbackNetwork }) {
                guard !Task.isCancelled, ContinuousClock.now < end, let self, downloads.lyrics.onScreen,
                      stoppedOnDrop(of: id, generation: generation) else { return }
                if Self.isBack(now, after: last) { return carryOn() }
                last = now
            }
        }
    }

    /// Staying on the network the song stopped on says nothing
    static func isBack(_ network: Bool?, after last: Bool?) -> Bool {
        network != nil && network != last
    }

    /// A pause, sleep timer, lost output or call leaves it to Play
    func forgetCarryOn() {
        // Marked mid-reopen too, so giving up later won't wait for the network
        playback.carriedOn = playback.reopen?.id
        if isStopped { reopenWait?.cancel() }
    }

    func stoppedOnDrop(of id: String, generation: UInt64) -> Bool {
        playback.generation == generation && isStopped && queue.current?.id == id && playback.reopening(id)
    }

    /// A full run of tries, a drop before it sounds stops it for good
    func carryOn() {
        guard let id = playback.reopen?.id else { return }
        playback.reopen?.tries = 0
        say(String(localized: "Back online; carrying on"))
        setPaused(false, user: false)
        if playback.reopening(id) { playback.carriedOn = id }
    }
}

private extension Downloads {
    /// Nil offline, else whether metered, so dead Wi-Fi to mobile data shows as a change
    var playbackNetwork: Bool? { online == true ? metered : nil }
}
