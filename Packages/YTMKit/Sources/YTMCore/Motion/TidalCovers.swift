import Foundation
import os

/// Tidal's moving album covers, found by ISRC from Deezer's keyless search as Tidal's own search wants an account
actor TidalCovers {
    /// Its embed player's, shipped to every visitor, which lookups by code take without an account
    private static let token = "vNVdglQOjFJJGG2U"
    /// Deezer signals quota exhaustion with HTTP 200 and error code 4, rest it briefly
    static let quotaCooldown: Duration = .seconds(60)
    /// Tidal refused the token, so neither it nor Deezer is asked again this launch
    private var withdrawn = false
    private var deezerBlockedUntil: ContinuousClock.Instant?

    /// The album's square cover, empty when Tidal surely has none, nil when it couldn't be asked, `forAlbum` false when
    /// the answer is the song's alone, as Deezer had no sure match or Tidal no edition of the album
    func covers(
        title: String, artist: String, album: String, duration: Int?, cellular: Bool
    ) async -> (covers: [MotionShape: MotionCover], forAlbum: Bool)? {
        await covers(title: title, artist: artist, album: album, duration: duration, cellular: cellular) { request in
            try await ThirdParty.shared.data(for: request)
        }
    }

    func covers(
        title: String, artist: String, album: String, duration: Int?, cellular: Bool,
        now: @Sendable () -> ContinuousClock.Instant = { .now },
        fetch: @Sendable (URLRequest) async throws -> Data
    ) async -> (covers: [MotionShape: MotionCover], forAlbum: Bool)? {
        guard !withdrawn, deezerBlockedUntil.map({ now() >= $0 }) ?? true else { return nil }
        do {
            guard let search = Self.search(title: title, artist: artist) else {
                throw YTMError(.parse, "Deezer's search address couldn't be made.")
            }
            let reply = try JSON(data: try await fetch(MotionLookup.request(search, cellular: cellular)))
            if Self.isDeezerQuotaError(reply) {
                let until = now() + Self.quotaCooldown
                deezerBlockedUntil = deezerBlockedUntil.map { max($0, until) } ?? until
                return nil
            }
            let found = reply["data"]
            // Other refusals come with 200 too, an error in place of results
            guard found.isArray else { throw YTMError(.parse, "Deezer's search answer couldn't be read.") }
            let isrcs = Self.isrcs(in: found.array, title: title, artist: artist, album: album, duration: duration)
            guard let first = isrcs.first else { return ([:], false) }
            let match = try await cover(of: first, album: album, cellular: cellular, fetch: fetch)
            // Another edition, as the clean one to an explicit one, may hold the cover, asked once Tidal surely has the album without
            guard match.cover == nil, match.named, isrcs.count > 1 else { return Self.answer(match) }
            do {
                let other = try await cover(of: isrcs[1], album: album, cellular: cellular, fetch: fetch)
                if other.cover != nil { return Self.answer(other) }
            } catch is CancellationError {
                return nil
            } catch let error as YTMError where error.kind == .network || error.status.map(HTTP.isTransient(status:)) == true {
                // Asked again, as a first ask that couldn't be made is
                throw error
            } catch {
                // An answer Tidal refused leaves the first's, so the album isn't asked again
            }
            return Self.answer(match)
        } catch is CancellationError {
            return nil
        } catch {
            Logger.motion.error("Tidal's cover couldn't be had: \(sentence(for: error), privacy: .public)")
            return nil
        }
    }

    static func isDeezerQuotaError(_ reply: JSON) -> Bool {
        reply["error", "code"].int == 4
    }

    /// The album's cover among the recording's editions
    private func cover(
        of isrc: String, album: String, cellular: Bool,
        fetch: @Sendable (URLRequest) async throws -> Data
    ) async throws -> (cover: MotionCover?, named: Bool) {
        guard let editions = Self.editions(of: isrc) else { throw YTMError(.parse, "Tidal's address couldn't be made.") }
        var request = MotionLookup.request(editions, cellular: cellular)
        request.setValue(Self.token, forHTTPHeaderField: "x-tidal-token")
        let items: JSON
        do {
            items = try JSON(data: try await fetch(request))["items"]
        } catch let error as YTMError where error.status == 404 {
            // Tidal hasn't this recording, which says nothing of the album's others
            return (nil, false)
        } catch let error as YTMError where error.status == 401 || error.status == 403 {
            withdrawn = true
            throw error
        }
        guard items.isArray else { throw YTMError(.parse, "Tidal's answer couldn't be read.") }
        return Self.cover(in: items.array, album: album)
    }

    private static func answer(_ match: (cover: MotionCover?, named: Bool)) -> (covers: [MotionShape: MotionCover], forAlbum: Bool) {
        (match.cover.map { [.square: $0] } ?? [:], match.named)
    }

    /// The ISRCs of Deezer's tracks surely the song, ones on its album first, two at most as one more edition is all asked
    static func isrcs(in tracks: [JSON], title: String, artist: String, album: String, duration: Int?) -> [String] {
        let sure = MotionLookup.sure(tracks, title: title, artist: artist, album: album, duration: duration) { track in
            (track["title"].string, track["artist", "name"].string.map { [$0] } ?? [], track["album", "title"].string, track["duration"].double)
        }
        var isrcs: [String] = []
        for track in sure {
            // Tidal finds nothing for one with spaces round it
            guard let isrc = track["isrc"].string?.trimmingCharacters(in: .whitespacesAndNewlines), !isrc.isEmpty, !isrcs.contains(isrc) else { continue }
            isrcs.append(isrc)
            if isrcs.count == 2 { break }
        }
        return isrcs
    }

    /// Top few Deezer matches for ISRC lookup
    static func search(title: String, artist: String) -> URL? {
        MotionLookup.url("api.deezer.com", "/search/track", [
            URLQueryItem(name: "q", value: "\(artist) \(title)"), URLQueryItem(name: "limit", value: "5"),
        ])
    }

    /// Enough editions of the song to find the album's cover without pulling a huge list
    static func editions(of isrc: String) -> URL? {
        MotionLookup.url("api.tidal.com", "/v1/tracks", [
            URLQueryItem(name: "isrc", value: isrc), URLQueryItem(name: "countryCode", value: "US"),
            URLQueryItem(name: "limit", value: "25"),
        ])
    }

    /// The first edition named as the song's album with a moving cover, `named` when any edition is, as only then is
    /// none the album's
    static func cover(in tracks: [JSON], album: String) -> (cover: MotionCover?, named: Bool) {
        let album = MotionLookup.album(album)
        guard !album.isEmpty else { return (nil, false) }
        var named = false
        for track in tracks where track["album", "title"].string.map(MotionLookup.album) == album {
            named = true
            if let cover = track["album", "videoCover"].string.flatMap(clip) { return (cover, true) }
        }
        return (nil, named)
    }

    /// The clip from a cover ID of five parts, its folders, nil for any other ID
    static func clip(_ id: String) -> MotionCover? {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isHexDigit } }) else { return nil }
        let folder = "https://resources.tidal.com/videos/" + parts.joined(separator: "/")
        guard let video = URL(string: folder + "/640x640.mp4"), HTTP.isAllowed(video) else { return nil }
        return MotionCover(video: video, still: nil)
    }
}
