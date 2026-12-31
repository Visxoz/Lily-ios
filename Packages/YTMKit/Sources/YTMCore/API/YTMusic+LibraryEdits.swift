import Foundation

extension YTMusic {
    /// Songs or actions YouTube takes in one playlist call.
    public static let perRequest = 100

    @concurrent
    public func rating(videoId: String) async throws -> Rating {
        let id = try Self.videoId(videoId)
        let cache = apiCache
        return try await cache.coalesceRating(for: id) {
            let next = try await self.edit("next", ["videoId": id], fieldMask: FieldMasks.rating)
            // Harvest the tabs' browse IDs from the same /next answer to save a separate lookup
            return (Rating(next: next), cache.storeTabIds(from: next, for: id))
        }
    }

    /// Throws `CancellationError` unless still on `channel`, nil taking whichever is in use
    @concurrent
    package func rate(videoId: String, _ rating: Rating, as channel: String?) async throws {
        let endpoint = switch rating {
        case .like: "like/like"
        case .dislike: "like/dislike"
        case .none: "like/removelike"
        }
        let identity: GoogleAuth.Identity? = if let channel { try await auth.identity(of: channel) } else { nil }
        _ = try await edit(
            endpoint, ["target": ["videoId": try Self.videoId(videoId)]], fieldMask: FieldMasks.signedInOnly, identity: identity
        )
    }

    /// Each marked as holding the songs only when it holds them all
    @concurrent
    public func playlists(adding videoIds: [String]) async throws -> [PlaylistOption] {
        let reply = try await edit(
            "playlist/get_add_to_playlist", ["videoIds": try videoIds.map(Self.videoId)],
            fieldMask: FieldMasks.getAddToPlaylist
        )
        guard let options = PlaylistOption.list(in: reply) else {
            throw YTMError(.parse, String(localized: "YouTube didn't list your playlists."))
        }
        return options
    }

    @concurrent
    func addToPlaylist(_ playlistId: String, videoIds: [String]) async throws {
        let actions = try videoIds.map { ["action": "ACTION_ADD_VIDEO", "addedVideoId": try Self.videoId($0)] }
        try await editPlaylist(playlistId, actions: actions)
    }

    /// YouTube refuses an add naming a song the playlist holds, so then only the ones it lacks go, answers how many went
    @concurrent
    public func addMissing(to playlistId: String, videoIds: [String]) async throws -> Int {
        let videoIds = try videoIds.map(Self.videoId)
        for start in stride(from: 0, to: videoIds.count, by: Self.perRequest) {
            do {
                try await addToPlaylist(playlistId, videoIds: Array(videoIds[start..<min(start + Self.perRequest, videoIds.count)]))
            } catch let error as YTMError where error.kind == .refused && videoIds.count > 1 {
                let held = try await playlistVideoIds(playlistId, limit: Self.cap(for: playlistId))
                // Songs before `start` went in just now, so they count as added rather than held
                let rest = Array(videoIds[start...])
                let missing = Self.missing(rest, from: held)
                guard missing.count < rest.count else { throw error }
                guard !missing.isEmpty else { return start }
                try await addToPlaylist(playlistId, videoIds: missing)
                return start + missing.count
            }
        }
        return videoIds.count
    }

    static func missing(_ videoIds: [String], from held: Set<String>) -> [String] {
        videoIds.filter { !held.contains($0) }
    }

    /// The create call takes only so many songs, so the rest are added after.
    @concurrent
    public func createPlaylist(title: String, videoIds: [String] = []) async throws -> String {
        let videoIds = try videoIds.map(Self.videoId)
        let first = Array(videoIds.prefix(Self.perRequest))
        let created = try await edit(
            "playlist/create", try Self.createPlaylistBody(title: title, videoIds: first),
            retries: 0, fieldMask: FieldMasks.createPlaylistResponse
        )
        guard let id = created["playlistId"].string, !id.isEmpty else {
            throw YTMError(.parse, String(localized: "YouTube didn't return the new playlist."))
        }
        for start in stride(from: first.count, to: videoIds.count, by: Self.perRequest) {
            do {
                try await addToPlaylist(id, videoIds: Array(videoIds[start..<min(start + Self.perRequest, videoIds.count)]))
            } catch {
                throw PartlySaved(playlistId: id, saved: start, reason: error)
            }
        }
        return id
    }

    static func createPlaylistBody(title: String, videoIds: [String]) throws -> [String: Any] {
        guard let title = Settings.named(title) else { throw YTMError(.refused, String(localized: "A playlist needs a name.")) }
        var body: [String: Any] = ["title": title, "privacyStatus": "PRIVATE"]
        if !videoIds.isEmpty { body["videoIds"] = videoIds }
        return body
    }

    /// Removes `tracks`, as its page has them, from one of the account's playlists.
    @concurrent
    public func removeFromPlaylist(_ playlistId: String, tracks: [Track]) async throws {
        let actions = try tracks.map { track in
            guard let entry = track.setVideoId else { throw YTMError(.refused, String(localized: "The song isn't in your playlist.")) }
            return ["action": "ACTION_REMOVE_VIDEO", "setVideoId": try Self.youtubeId(entry), "removedVideoId": try Self.videoId(track.id)]
        }
        try await editPlaylist(playlistId, actions: actions)
    }

    /// Moves the entry of one of the account's playlists to before the entry `before`, or last.
    @concurrent
    public func moveInPlaylist(_ playlistId: String, entry: String, before: String?) async throws {
        var action = ["action": "ACTION_MOVE_VIDEO_BEFORE", "setVideoId": try Self.youtubeId(entry)]
        // Without a successor YouTube moves it last (ytmusicapi's edit_playlist).
        if let before { action["movedSetVideoIdSuccessor"] = try Self.youtubeId(before) }
        try await editPlaylist(playlistId, actions: [action])
    }

    /// Renames and describes in one call, nil leaving either as it is
    @concurrent
    public func editPlaylistDetails(_ playlistId: String, title: String?, description: String?) async throws {
        let actions = try Self.detailsActions(title: title, description: description)
        try await editPlaylist(playlistId, actions: actions)
    }

    /// A blank name refused, an empty description clearing it
    static func detailsActions(title: String?, description: String?) throws -> [[String: String]] {
        var actions: [[String: String]] = []
        if let title {
            guard let title = Settings.named(title) else { throw YTMError(.refused, String(localized: "A playlist needs a name.")) }
            actions.append(["action": "ACTION_SET_PLAYLIST_NAME", "playlistName": title])
        }
        if let description {
            let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
            actions.append(["action": "ACTION_SET_PLAYLIST_DESCRIPTION", "playlistDescription": trimmed])
        }
        return actions
    }

    @concurrent
    public func setPrivacy(_ privacy: PlaylistPrivacy, ofPlaylist playlistId: String) async throws {
        try await editPlaylist(playlistId, actions: [["action": "ACTION_SET_PLAYLIST_PRIVACY", "playlistPrivacy": privacy.rawValue]])
    }

    @concurrent
    public func deletePlaylist(_ playlistId: String) async throws {
        // DeletePlaylistResponse has no `actions` field, only responseContext/command
        _ = try await edit("playlist/delete", ["playlistId": try Self.youtubeId(playlistId)], fieldMask: FieldMasks.signedInOnly)
    }

    /// An upload's song by `Track.uploadEntity` or album by `Route.uploadEntity`, YouTube keeps no copy
    @concurrent
    public func deleteUpload(entity: String) async throws {
        try Self.performed(try await edit(
            "music/delete_privately_owned_entity", try Self.deleteUploadBody(entity), fieldMask: FieldMasks.editResponse
        ))
    }

    /// As ytmusicapi's `delete_upload_entity`, an album's ID longer than other edits' as it grows with its names
    static func deleteUploadBody(_ entity: String) throws -> [String: String] {
        ["entityId": try youtubeId(entity, max: 1_024)]
    }

    /// Saves an album or playlist to the library, by the playlist ID its header carries, or removes it.
    @concurrent
    public func setSaved(_ saved: Bool, playlistId: String) async throws {
        let target = ["target": ["playlistId": try Self.youtubeId(playlistId)]]
        try Self.performed(try await edit(saved ? "like/like" : "like/removelike", target, fieldMask: FieldMasks.editResponse))
    }

    /// Whether a song is in the library, read off the menu YouTube's queue gives it, nil when it can't be kept there
    @concurrent
    public func songLibrary(videoId: String) async throws -> SongLibrary? {
        let reply = try await edit("music/get_queue", ["videoIds": [try Self.videoId(videoId)]], fieldMask: FieldMasks.songLibrary)
        return SongLibrary(queue: reply)
    }

    /// Saves a song to the library or takes it out, by one of `SongLibrary`'s tokens
    @concurrent
    public func setSongLibrary(token: String) async throws {
        try await feedback(token, "Sign in to change your library.", refused: String(localized: "YouTube didn't make the change."))
    }

    /// Subscribes to an artist by the channel its header carries, or unsubscribes.
    @concurrent
    public func setSubscribed(_ subscribed: Bool, channelId: String) async throws {
        let channels = ["channelIds": [try Self.youtubeId(channelId)]]
        try Self.performed(try await edit(
            subscribed ? "subscription/subscribe" : "subscription/unsubscribe", channels, fieldMask: FieldMasks.editResponse
        ))
    }

    /// A refused edit, such as one to a full playlist, still answers 200, so each reply's status is checked.
    private func editPlaylist(_ playlistId: String, actions: [[String: String]]) async throws {
        let playlistId = try Self.youtubeId(playlistId)
        for start in stride(from: 0, to: actions.count, by: Self.perRequest) {
            let chunk = Array(actions[start..<min(start + Self.perRequest, actions.count)])
            let reply = try await edit(
                "browse/edit_playlist", ["playlistId": playlistId, "actions": chunk],
                fieldMask: FieldMasks.editPlaylistResponse
            )
            guard Self.succeeded(reply) else { throw Self.playlistRefusal(reply) }
        }
    }

    static func succeeded(_ reply: JSON) -> Bool {
        reply["status"].string == "STATUS_SUCCEEDED"
    }

    /// An account without a channel is asked to make one before it can share a playlist.
    static func playlistRefusal(_ reply: JSON) -> YTMError {
        reply.contains(key: "channelCreationFormEndpoint")
            ? YTMError(.refused, String(localized: "The account needs a YouTube channel to share playlists."))
            : YTMError(.refused, String(localized: "YouTube didn't change the playlist."))
    }

    /// For answers without a status: a change YouTube held back comes with a dialog instead (ytmusicapi's
    /// validate_write_response).
    static func performed(_ reply: JSON) throws {
        if reply["actions"][0]["showEngagementPanelEndpoint"].exists {
            throw YTMError(.refused, String(localized: "YouTube didn't make the change."))
        }
    }

    /// Throws unless `id` looks like a playlist, channel or entry ID, so nothing else reaches an edit request.
    static func youtubeId(_ id: String, max: Int = 64) throws -> String {
        guard (1...max).contains(id.utf8.count), id.isYouTubeIDText else { throw YTMError(.parse, String(localized: "That isn't a YouTube ID.")) }
        return id
    }

    /// `id`, should it be a video's, so no other ID ever goes in as a song.
    static func videoId(_ id: String) throws -> String {
        guard id.isYouTubeVideoID else { throw YTMError(.parse, String(localized: "That isn't a YouTube song.")) }
        return id
    }

    /// Creating passes `retries` 0, as a timed-out create YouTube carried out would make a second playlist, deletes
    /// retry, as with none a timed-out one fails all the same
    private func edit(
        _ endpoint: String, _ body: [String: Any], retries: Int = InnerTube.retries, fieldMask: String? = nil,
        identity: GoogleAuth.Identity? = nil
    ) async throws -> JSON {
        try await accountRequest("Sign in to change your library.") {
            try await innerTube.post(endpoint, body: body, retries: retries, fieldMask: fieldMask, identity: identity)
        }
    }
}

extension StringProtocol {
    /// YouTube ID characters only, true when empty so callers check length
    package var isYouTubeIDText: Bool {
        utf8.allSatisfy { b in
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
                || b == UInt8(ascii: "-") || b == UInt8(ascii: "_")
        }
    }

    package var isYouTubeVideoID: Bool { utf8.count == 11 && isYouTubeIDText }
}

/// Made with only its first songs, adding the rest failed
public struct PartlySaved: Error {
    public let playlistId: String
    public let saved: Int
    public let reason: any Error
}

/// A song's place in the library, with the tokens its menu carries to change that
public struct SongLibrary: Sendable, Equatable {
    public var saved: Bool
    public let add: String
    public let remove: String

    /// The token that flips it
    public var toggle: String { saved ? remove : add }
}

extension SongLibrary {
    /// The default icon says which way the default endpoint goes, `isToggled` whether the other one is showing
    init?(queue reply: JSON) {
        let song = Renderers.panelVideo(reply["queueDatas"][0]["content"])
        for item in song["menu", "menuRenderer", "items"].elements {
            let toggle = item["toggleMenuServiceItemRenderer"]
            let removes: Bool
            switch toggle["defaultIcon", "iconType"].string ?? "" {
            case "BOOKMARK_BORDER", "LIBRARY_ADD": removes = false
            case "BOOKMARK", "LIBRARY_SAVED": removes = true
            default: continue
            }
            guard let first = YTMusic.feedbackToken(toggle["defaultServiceEndpoint", "feedbackEndpoint", "feedbackToken"].string),
                  let second = YTMusic.feedbackToken(toggle["toggledServiceEndpoint", "feedbackEndpoint", "feedbackToken"].string)
            else { continue }
            add = removes ? second : first
            remove = removes ? first : second
            saved = removes != (toggle["isToggled"].bool == true)
            return
        }
        return nil
    }
}

extension Rating {
    init(next: JSON) {
        let status = next["playerOverlays", "playerOverlayRenderer", "actions"][0]["likeButtonRenderer", "likeStatus"].string
        self = status.flatMap(Rating.init(rawValue:)) ?? .none
    }

    /// From a row's menu, whose like button needn't come first
    init(menu: JSON) {
        let status = menu["menuRenderer", "topLevelButtons"].elements.lazy.compactMap { $0["likeButtonRenderer", "likeStatus"].string }.first
        self = status.flatMap(Rating.init(rawValue:)) ?? .none
    }
}

extension PlaylistOption {
    /// Nil when the reply holds no list.
    static func list(in reply: JSON) -> [PlaylistOption]? {
        let playlists = reply["contents"][0]["addToPlaylistRenderer", "playlists"]
        guard playlists.isArray else { return nil }
        return playlists.elements.compactMap { item in
            let option = item["playlistAddToOptionRenderer"]
            guard let id = option["playlistId"].string, let title = option["title"].text else { return nil }
            return PlaylistOption(id: id, title: title, contains: option["containsSelectedVideos"].string == "ALL")
        }
    }
}
