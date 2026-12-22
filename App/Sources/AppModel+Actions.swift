import Foundation
import LinkPresentation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YTMCore
import YTMPlayback

enum HeaderAction {
    case play, shuffle, radio
}

extension AppModel {
    /// A card opens its page, a song card plays with a radio after it
    func activate(_ card: Card) {
        guard let route = card.route else { return play(card) }
        switch route {
        case .album, .playlist:
            // The header's cover is the card's, so its fetch overlaps the page's rather than following it.
            // An artist's header is a wide banner, never the card's square, so it isn't fetched ahead.
            if !skipsPrefetch, let url = card.thumbnail {
                Task { _ = await ImagePipeline.shared.image(for: url, pixelEdge: ImagePipeline.playerEdge) }
            }
        default:
            break
        }
        open(route)
    }

    /// A playlist opened while it's still joining the queue can start where the queue got to
    func play(_ card: Card) {
        let generation = pageGeneration
        Task { [weak self] in
            guard let self, generation == pageGeneration else { return }
            guard let route = card.route, let load = cardPage(card) else { return await player.play(card) }
            let edits = pageEdits[route]
            var read: PlayerController.PlaylistStep?
            await player.play(card, page: { [weak self] in
                let page = try await load()
                guard let self, generation == pageGeneration else { throw CancellationError() }
                if let page, case .tracks? = page.more {
                    // A refresh or edit may have replaced the page while we waited
                    let kept = pageCache[route]
                    let matches = edits == pageEdits[route] && kept?.page == page
                    read = playlistStep(for: route, firstVersion: matches ? kept?.firstVersion : nil)
                }
                return page
            }, read: { @MainActor page in
                guard let read else { throw CancellationError() }
                return try await read(page)
            })
        }
    }

    /// A playlist's own radio, else one from its first song.
    func startRadio(from card: Card) {
        Task { await player.startRadio(from: card, page: cardPage(card)) }
    }

    /// Play and Start radio can use the same fresh albums and artists a screen would open
    private func cardPage(_ card: Card) -> PlayerController.CardPage? {
        guard let route = card.route, [.album, .playlist, .podcast, .artist].contains(card.kind) else { return nil }
        let generation = pageGeneration
        let publicArtist = card.kind == .artist && !route.isUpload
        let readsDisk = publicArtist || (card.kind == .album && !route.isUpload)
        return { [weak self] in
            guard let self, generation == pageGeneration else { throw CancellationError() }
            if readsDisk, pageCache[route] == nil, pageLoads[route] == nil {
                await seedSaved(route)
            }
            try Task.checkCancellation()
            guard generation == pageGeneration else { throw CancellationError() }
            if let kept = keptPage(route), kept.isFresh(for: route), !publicArtist || !kept.page.headerTracks.isEmpty {
                return kept.page
            }
            // Only the songs are needed on a miss, leave the discography alone
            if publicArtist { return nil }
            return try await fetchPage(route)
        }
    }

    func perform(_ action: HeaderAction, on page: Page, from model: PageModel?) {
        let rest = model?.rest(in: self)
        // A filtered header queues only what the reader can see, never save that as the full list
        let read = rest?.page.headerTracks.count == page.headerTracks.count ? rest?.read : nil
        Task {
            switch action {
            case .play: await player.play(page, read: read)
            case .shuffle: await player.play(page, shuffle: true, read: read)
            case .radio:
                if let radio = page.header?.radioId { await player.startRadio(playlistId: radio) }
            }
        }
    }

    func isPlaying(_ track: Track) -> Bool {
        player.isCurrent(track.id)
    }

    /// How the account rated `track`, the playing song's as looked up, others as rated this session or listed
    func rating(of track: Track) -> Rating {
        isPlaying(track) ? player.rating : settings.rating(of: track)
    }

    /// `.none` removes either rating. The player says how it went and skips a disliked song that is playing.
    func rate(_ track: Track, _ requested: Rating) {
        // Unliking waits out its Undo
        guard rating(of: track) == .like, requested != .dislike else { return player.rate(requested, track: track) }
        let key = UUID()
        let playing = isPlaying(track)
        player.heldUnlikes[track.id] = key
        player.showRating(.none, of: track.id)
        holdEdit(
            "Removed from your liked songs", touches: [.likedSongs, .librarySongs],
            failure: { "Couldn't rate the song: \($0)" },
            send: { [player] in
                // Rating it again since settled it
                guard player.heldUnlikes[track.id] == key else { return }
                player.heldUnlikes[track.id] = nil
                if let error = await player.sendRating(.none, of: track, before: .like, playing: playing).value { throw error }
            },
            putBack: { [player] refused in
                // Undo unless rated again since, a refusal unless unliked again since
                let held = player.heldUnlikes[track.id]
                guard refused ? held == nil : held == key else { return }
                player.heldUnlikes[track.id] = nil
                player.putBackRating(.like, over: .none, of: track.id)
            }
        )
    }

    func addToPlaylist(_ track: Track) {
        addToPlaylist([track])
    }

    func addToPlaylist(_ tracks: [Track]) {
        present(.addToPlaylist(tracks))
    }

    func showCredits(of track: Track) {
        present(.credits(track))
    }

    func showVersions(of track: Track) {
        present(.versions(track))
    }

    func pickSleepTime() {
        present(.sleepTimer)
    }

    /// From Now Playing it stacks on it
    func present(_ wanted: AppSheet) {
        if sheet == .nowPlaying { nowPlayingSheet = wanted } else { sheet = wanted }
    }

    func openArtist(of track: Track) {
        if let id = track.firstArtistId { open(.artist(id)) }
    }

    /// Cards and some rows don't name the album, so it's looked up on the tap
    func openAlbum(of track: Track) {
        if let album = track.album { return open(.album(album.id)) }
        func place() -> (AppTab, [Route], AppSheet?, AppSheet?, Bool) {
            (tab, navigation(for: tab).routes, sheet, nowPlayingSheet, lyricShare == nil)
        }
        let start = place()
        Task {
            let found = await Result { try await api.album(ofSong: track.id) }
            // Not over wherever they've gone since
            guard place() == start else { return }
            switch found {
            case .success(let album): open(.album(album.id))
            case .failure(let error): showToast("\(sentence(for: error))")
            }
        }
    }

    /// The pasteboard never prompts or fails, so the toast always confirms.
    func copyLink(_ link: String) {
        if JamInvite.isPrivateText(link) {
            UIPasteboard.general.setItems(
                [[UTType.utf8PlainText.identifier: link]],
                options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(600)]
            )
        } else {
            UIPasteboard.general.string = link
        }
        showToast("Link copied")
    }

    /// UIKit's sheet, as Messenger's extension closes at once on ShareLink's
    func share(_ link: String, title: String) {
        guard let url = URL(string: link) else { return }
        share(SharedItem(item: url, title: title))
    }

    func share(_ invite: JamInvite) {
        guard player.jam?.shareableInvite == invite, let page = URL(string: JamInvite.invitePage) else { return }
        share(SharedItem(item: page, title: String(localized: "Join Jam"), invite: invite))
    }

    /// Also the sheet's thumbnail
    func share(_ image: UIImage, title: String) {
        share(SharedItem(item: image, title: title))
    }

    /// A file from `URL.sharedFile`, discarded with its folder once the sheet closes, then `closed`, `preview` as the thumbnail
    func share(file url: URL, preview: UIImage? = nil, title: String, closed: @escaping @MainActor () -> Void = {}) {
        let remove: @Sendable () -> Void = {
            LyricVideo.discard(url)
            // A hop, so the caller hears of it only after this returns
            Task { @MainActor in closed() }
        }
        guard let sheet = share(SharedItem(item: url, title: title, image: preview)) else { return remove() }
        sheet.completionWithItemsHandler = { @Sendable _, _, _, _ in remove() }
    }

    /// Over whatever is in front, Now Playing's sheets too
    @discardableResult private func share(_ item: SharedItem) -> UIActivityViewController? {
        guard var top = UIApplication.shared.activeWindow?.rootViewController else { return nil }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        if item.invite != nil {
            // Lily's own Copy action keeps the invite local and sets an expiry
            sheet.excludedActivityTypes = [.copyToPasteboard, .addToReadingList]
        }
        // The open Duo's and iPad's popover needs an anchor or UIKit throws, centred so iOS keeps it off the fold
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = top.view.bounds
            popover.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
        return sheet
    }
}

/// Gives the sheet its title, nonisolated as UIKit calls it on any thread
nonisolated private final class SharedItem: NSObject, UIActivityItemSource {
    /// A link, a file or a `UIImage`
    let item: Any
    let title: String
    let invite: JamInvite?
    /// A file's thumbnail, an image is its own
    let image: UIImage?

    init(item: Any, title: String, image: UIImage? = nil, invite: JamInvite? = nil) {
        self.item = item
        self.title = title
        self.invite = invite
        self.image = image ?? item as? UIImage
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { item }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        // Keep the secret out of the placeholder and the link preview
        guard let invite else { return item }
        guard let activityType, activityType != .copyToPasteboard, activityType != .addToReadingList else { return nil }
        return URL(string: invite.shareLink)
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = title
        // A file's path means nothing to people, the thumbnail and title say what it is
        if let url = item as? URL, !url.isFileURL {
            metadata.originalURL = url
            metadata.url = url
        } else if let image {
            let provider = NSItemProvider(object: Self.metadataPreview(for: image))
            metadata.imageProvider = provider
            metadata.iconProvider = provider
        }
        return metadata
    }

    /// Downscales share-sheet header previews so LinkPresentation never encodes a full 1080p card
    private static func metadataPreview(for image: UIImage) -> UIImage {
        let maxEdge = 192
        guard let cgImage = image.cgImage else { return image }
        let longest = max(cgImage.width, cgImage.height)
        guard longest > maxEdge else { return image }
        // scaleDown sizes the shorter side, so that's scaled to keep the longer one at maxEdge
        let shorterEdge = max(1, min(cgImage.width, cgImage.height) * maxEdge / longest)
        guard let scaled = autoreleasepool(invoking: { ImagePipeline.scaleDown(cgImage, edge: shorterEdge) }) else { return image }
        return UIImage(cgImage: scaled, scale: 1, orientation: image.imageOrientation)
    }
}
