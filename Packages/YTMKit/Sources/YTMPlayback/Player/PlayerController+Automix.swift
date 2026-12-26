import YTMAudio
import YTMCore

extension PlayerController {
    /// What Automix is doing with the song playing, nil with Automix off, nothing playing or `showsAutomix` unset
    public var automixState: AutomixState? {
        // The engine's word on a new song follows the song itself
        reportedAutomix.flatMap { $0.id == playback.itemID ? $0 : nil }
    }

    /// False for what Automix never mixes, an episode, a receiver or a Jam
    public var canAutomix: Bool {
        // `syncingJam` can stop at the guest, which isn't observed, so `jam` is read first
        casting == nil && current?.isEpisode == false && (jam == nil || !syncingJam)
    }

    /// The song up next and whether Automix is to mix into it, known before the engine has it queued
    public var automixNext: (track: Track, mixes: Bool)? {
        queue.peekNext(repeat: repeatMode).map { ($0, loop == nil && isAutomixing(to: $0) && !startsApart($0)) }
    }

    func followAutomix() {
        let reports = showsAutomix && applied?.automix == true
        guard audio.reportsAutomix != reports else { return }
        audio.reportsAutomix = reports
        if !reports { reportedAutomix = nil }
    }
}
