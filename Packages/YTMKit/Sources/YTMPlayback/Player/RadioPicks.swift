import YTMCore

/// The songs played since launch, so radios leave them out, never saved and forgetting the first heard past `limit`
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
    /// Leaves out heard songs, videos with `songsOnly` and songs over `maxMinutes` unless it's 0, unknown lengths
    /// staying, bringing back heard songs if none would be left, then the whole list
    func radioPicks(heard: HeardSongs, maxMinutes: Int, songsOnly: Bool) -> [Track] {
        let maxSeconds = maxMinutes > 0 ? maxMinutes * 60 : Int.max
        let allowed = filter { ($0.duration ?? 0) <= maxSeconds && !(songsOnly && $0.isVideo) }
        let fresh = allowed.filter { !heard.contains($0.id) }
        if !fresh.isEmpty { return fresh }
        return allowed.isEmpty ? self : allowed
    }
}

extension PlayerController {
    /// A radio's or autoplay's songs as the settings ask, blocked artists' left out first so the fallbacks never bring
    /// them back, empty if every song is by one
    func radioPicks(_ tracks: [Track]) -> [Track] {
        tracks.leavingOut(settings.blocked).radioPicks(heard: heard, maxMinutes: settings.value.radioMaxMinutes, songsOnly: settings.value.radioSongsOnly)
    }
}
