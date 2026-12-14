import Foundation
import LinkPresentation
import SwiftUI
import UIKit
import YTMCore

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

    /// From the page cached, its whole copy kept once queued so it opens whole
    func play(_ card: Card) {
        let generation = pageGeneration
        let edits = card.route.flatMap { pageEdits[$0] }
        Task {
            await player.play(card, page: cardPage(card), whole: { [self] whole in
                // Only over a copy still half-loaded, as one completed meanwhile may be newer, and for this account.
                // Unedited meanwhile too, as an uploaded artist's songs can be deleted while the rest loads
                guard generation == pageGeneration, let route = card.route, let kept = pageCache[route], kept.page.more != nil,
                      edits == pageEdits[route]
                else { return }
                pageCache[route]?.page = whole.keepingLibraryState(of: kept.page)
                pageCache[route]?.version = nextPageVersion()
                resave(route)
            })
        }
    }

    /// A playlist's own radio, else one from its first song.
    func startRadio(from card: Card) {
        Task { await player.startRadio(from: card, page: cardPage(card)) }
    }

    /// An album's, playlist's or uploaded artist's page fresh in the cache, else fetched into it
    private func cardPage(_ card: Card) -> (@MainActor @Sendable () async throws -> Page)? {
        guard let route = card.route, [.album, .playlist, .podcast].contains(card.kind) || route.isUpload else { return nil }
        return { [self] in
            // An expired copy may be missing songs added since.
            if let kept = pageCache[route], kept.isFresh(for: route) { return kept.page }
            return try await fetchPage(route)
        }
    }

    func perform(_ action: HeaderAction, on page: Page) {
        Task {
            switch action {
            case .play: await player.play(page)
            case .shuffle: await player.play(page, shuffle: true)
            case .radio:
                if let radio = page.header?.radioId { await player.startRadio(playlistId: radio) }
            }
        }
    }

    func isPlaying(_ track: Track) -> Bool {
        player.current?.id == track.id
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
    private func present(_ wanted: AppSheet) {
        if sheet == .nowPlaying { nowPlayingSheet = wanted } else { sheet = wanted }
    }

    func openArtist(of track: Track) {
        if let id = track.firstArtistId { open(.artist(id)) }
    }

    func openAlbum(of track: Track) {
        if let album = track.album { open(.album(album.id)) }
    }

    /// The pasteboard never prompts or fails, so the toast always confirms.
    func copyLink(_ link: String) {
        UIPasteboard.general.string = link
        showToast("Link copied")
    }

    /// UIKit's sheet, as Messenger's extension closes at once on ShareLink's
    func share(_ link: String, title: String) {
        guard let url = URL(string: link) else { return }
        share(SharedItem(item: url, title: title))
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
    /// A file's thumbnail, an image is its own
    let image: UIImage?

    init(item: Any, title: String, image: UIImage? = nil) {
        self.item = item
        self.title = title
        self.image = image ?? item as? UIImage
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { item }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        item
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
