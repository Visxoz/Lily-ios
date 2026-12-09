import Foundation

extension Renderers {
    static let episodeType = "MUSIC_VIDEO_TYPE_PODCAST_EPISODE"

    /// A show's browse ID is its playlist's ID after this
    static let showPrefix = "MPSP"

    /// An episode's show, else linked artists, else the names first in `segments`
    static func artists(_ runs: [JSON], type: String?, language: String, else segments: @autoclosure () -> [[JSON]]) -> [ArtistRef] {
        let artists = type == episodeType ? shows(runs) : linkedArtists(runs)
        return artists.isEmpty ? unlinkedArtists(segments(), language: language) : artists
    }

    /// No ID, as a show is no artist page
    static func shows(_ runs: [JSON]) -> [ArtistRef] {
        runs.compactMap { run in
            guard let name = run["text"].string, case (.podcast, _)? = page(run["navigationEndpoint"]) else { return nil }
            return ArtistRef(id: nil, name: name)
        }
    }

    /// The show's playlist ID, which Go to podcast and its speed take
    static func showId(_ runs: [JSON]) -> String? {
        runs.lazy.compactMap { run in
            guard case (.podcast, let id)? = page(run["navigationEndpoint"]) else { return nil }
            return id
        }.first
    }

    static func episodeDetails(_ segments: [[JSON]], language: String) ->(text: String, day: Date?) {
        let texts = segments.filter { segment in !segment.contains { $0["navigationEndpoint"].exists } }
            .map(text)
            .filter { !YouTubeLocale.isTypeLabel($0, language: language) && Formatting.seconds($0) == nil }
        return (
            texts.map { Formatting.episodeText($0, language: language) }.joined(separator: " • "),
            texts.lazy.compactMap { Formatting.episodeDay($0, language: language) }.first
        )
    }

    static func episode(_ renderer: JSON, language: String = InnerTube.english) -> Track? {
        guard let id = renderer["onTap", "watchEndpoint", "videoId"].string, !id.isEmpty,
              let title = renderer["title"].text, !title.isEmpty
        else { return nil }
        let length = renderer["playbackProgress", "musicPlaybackProgressRenderer", "durationText"].runs.last?["text"].string
        let date = segments(renderer["subtitle"].runs).map(text).first { !YouTubeLocale.isViewCount($0) }
        let show = renderer["secondTitle"].runs
        var track = Track(
            id: id, title: title, artists: shows(show),
            thumbnail: Thumbnail.pick(Thumbnail.list(in: renderer), edge: Thumbnail.row),
            episode: [date, length].compactMap(\.self).map { Formatting.episodeText($0, language: language) }.joined(separator: " • "),
            showId: showId(show)
        )
        track.published = date.flatMap { Formatting.episodeDay($0, language: language) }
        return track
    }
}
