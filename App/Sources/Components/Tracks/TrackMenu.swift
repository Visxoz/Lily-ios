import SwiftUI
import YTMCore

struct TrackMenu: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        // The player says what it queued.
        Button("Play next") { app.player.playNext([track]) }
        Button("Add to queue") { app.player.addToQueue([track]) }
        SelectItem(track: track)
        if track.seedsRadio {
            Button("Start radio") { app.player.startRadio(from: track) }
        }
        TrackDownloadItem(track: track)
        ListenedItem(episode: track)

        TrackLibraryMenu(track: track)
        HistoryItem(track: track)

        Divider()
        TrackLinks(track: track)
    }
}

/// An episode's show, in place of an artist and album
struct PodcastLink: View {
    let episode: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        Button("Go to podcast") { if let show = episode.showId { app.open(.podcast(show)) } }
            .disabled(episode.showId == nil)
    }
}

/// The pages a song came from, shared by rows, song cards and the queue
struct SourceLinks: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        if track.isEpisode {
            PodcastLink(episode: track)
        } else {
            Button("Go to artist") { app.openArtist(of: track) }
                .disabled(track.firstArtistId == nil)
            Button("Go to album") { app.openAlbum(of: track) }
                .disabled(!track.mayHaveAlbum)
        }
    }
}

struct TrackLinks: View {
    let track: Track

    var body: some View {
        SourceLinks(track: track)
        SongInfoItems(track: track)
        LinkItems(link: track.link, title: track.title)
        if let artist = track.artists.first { BlockItem(artist: artist) }
        SpareItem(track: track)
        BlockSongItem(track: track)
    }
}

/// Undoes the AI list for an artist it names wrongly, its own view so only it follows the settings
struct SpareItem: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        if let artist = app.aiListedArtist(of: track) {
            Button(app.spareTitle(artist)) { app.toggleSpared(artist) }
        }
    }
}

struct TrackLibraryMenu: View {
    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.ownPlaylist) private var ownPlaylist
    @Environment(\.localPlaylist) private var localPlaylist

    var body: some View {
        Divider()
        if app.isSignedIn {
            let rating = app.rating(of: track)
            Button(rating == .like ? "Remove from liked songs" : "Like") { app.rate(track, .like) }
            Button(rating == .dislike ? "Remove dislike" : "Dislike") { app.rate(track, .dislike) }
            // A row may not say its rating, as a song radio's don't, so it's offered to clear.
            if !app.isPlaying(track) {
                Button("Remove rating") { app.rate(track, .none) }
            }
            SongLibraryItem(track: track)
        }
        // Signed out, to the phone's own playlists
        Button("Save to playlist") { app.addToPlaylist(track) }
        if app.isSignedIn {
            if app.canPin { PinItem(card: Card(song: track)) }
            if let ownPlaylist {
                Button("Remove from playlist") { app.removeFromPlaylist(track, in: ownPlaylist) }
            }
            DeleteUploadItem(track: track)
        }
        if let localPlaylist {
            Button("Remove from playlist") { app.removeLocally([track], from: localPlaylist) }
        }
    }
}

/// Only the playing song's library state is known, so only its menus offer it
struct SongLibraryItem: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        if let library = app.songLibrary(of: track) {
            Button(library.saved ? "Remove from library" : "Save to library") { app.toggleSongLibrary(track) }
        }
    }
}

struct CardMenu: View {
    let card: Card

    @Environment(AppModel.self) private var app

    var body: some View {
        if card.kind != .genre {
            Button("Play") { app.play(card) }
            if card.seedsRadio {
                Button("Start radio") { app.startRadio(from: card) }
            }
            PinItem(card: card)
            FolderItem(card: card)
            if !app.isSignedIn, card.savesLocally {
                Button(app.locals.library.isSaved(card) ? "Remove from library" : "Save to library") { app.toggleSavedLocally(card) }
            }
        }
        CardDownloadItem(card: card)
        if let track = card.track {
            ListenedItem(episode: track)
            Button("Save to playlist") { app.addToPlaylist(track) }
            SourceLinks(track: track)
            SongInfoItems(track: track)
        }
        if let link = card.link { LinkItems(link: link, title: card.title) }
        if let artist = card.artist ?? card.track?.artists.first { BlockItem(artist: artist) }
        if let track = card.track { BlockSongItem(track: track) }
    }
}

struct LinkItems: View {
    let link: String
    /// Given so the share sheet needn't fetch the page for its title.
    let title: String

    @Environment(AppModel.self) private var app

    var body: some View {
        Button("Copy link") { app.copyLink(link) }
        Button("Share") { app.share(link, title: title) }
    }
}

/// Needs no sign-in, as blocks are kept on the phone.
struct BlockItem: View {
    let artist: ArtistRef

    @Environment(AppModel.self) private var app

    var body: some View {
        Button(app.blockTitle(artist)) { app.toggleBlock(artist) }
    }
}

/// Uploads are the account's own and episodes have no takes, videos never have credits either
struct SongInfoItems: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        if !track.isEpisode, !track.isUpload {
            if !track.isVideo {
                Button("View song credits") { app.showCredits(of: track) }
            }
            Button("Other versions") { app.showVersions(of: track) }
        }
    }
}

/// Not interested, kept on the phone too, episodes left out
struct BlockSongItem: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        if !track.isEpisode {
            Button(app.isBlocked(song: track) ? "Unblock song" : "Block song") { app.toggleBlock(song: track) }
        }
    }
}

struct PinItem: View {
    let card: Card

    @Environment(AppModel.self) private var app

    var body: some View {
        if app.canPin {
            Button(app.pinTitle(card)) { app.togglePin(card) }
        }
    }
}

/// Folders group playlists alone, as Spotify's do
struct FolderItem: View {
    let card: Card

    @Environment(AppModel.self) private var app

    var body: some View {
        if card.kind == .playlist, app.canPin {
            Button("Move to folder") { app.sheet = .moveToFolder(card) }
        }
    }
}
