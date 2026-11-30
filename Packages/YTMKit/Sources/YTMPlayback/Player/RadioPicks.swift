import YTMCore

/// Songs played since launch, which radios leave out, never saved
struct HeardSongs {
    static let limit = 1_000
    private var ids: Set<String> = []
    /// In the order first heard
    private var order: [String] = []

    func contains(_ id: String) -> Bool { ids.contains(id) }

    mutating func insert(_ id: String) {
        guard ids.insert(id).inserted else { return }
        order.append(id)
        if order.count > Self.limit { ids.remove(order.removeFirst()) }
    }
}

extension [Track] {
    /// `maxMinutes` 0 is no limit, falling back to heard songs then the whole list
    func radioPicks(heard: HeardSongs, maxMinutes: Int, songsOnly: Bool) -> [Track] {
        let maxSeconds = maxMinutes > 0 ? maxMinutes * 60 : Int.max
        let allowed = filter { ($0.duration ?? 0) <= maxSeconds && !(songsOnly && ($0.isVideo || $0.isEpisode)) }
        let fresh = allowed.filter { !heard.contains($0.id) }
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
