import YTMCore

extension [Track] {
    /// `maxMinutes` 0 is no limit, falling back to heard songs then the whole list
    func radioPicks(heard: LRUCache<String, Void>, maxMinutes: Int, songsOnly: Bool) -> [Track] {
        let maxSeconds = maxMinutes > 0 ? maxMinutes * 60 : Int.max
        let allowed = filter { ($0.duration ?? 0) <= maxSeconds && !(songsOnly && ($0.isVideo || $0.isEpisode)) }
        let fresh = allowed.filter { heard.peek($0.id) == nil }
        if !fresh.isEmpty { return fresh }
        return allowed.isEmpty ? self : allowed
    }
}

extension PlayerController {
    /// Blocked artists are left out first so the fallbacks never bring them back
    func radioPicks(_ tracks: [Track]) -> [Track] {
        tracks.leavingOut(settings.blocked).radioPicks(heard: heard, maxMinutes: settings.value.radioMaxMinutes, songsOnly: settings.value.radioSongsOnly)
    }
}
