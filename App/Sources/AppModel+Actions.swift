import Foundation
import LinkPresentation
import SwiftUI
import UIKit
import YTMCore

enum HeaderAction {
    case play, shuffle, radio
}

extension AppModel {
    /// A card opens its page; a song card plays, with a radio after it.
    func activate(_ card: Card, displayScale: CGFloat) {
        guard let route = card.route else { return play(card) }
        switch route {
        case .album, .playlist:
            // The header's cover is the card's, so its fetch overlaps the page's rather than following it.
            // An artist's header is a wide banner, never the card's square, so it isn't fetched ahead.
            if let url = card.thumbnail {
                let pixels = ArtworkImage.pixels(edge: Metrics.headerArt, scale: displayScale)
                Task { _ = await ImagePipeline.shared.image(for: url, pixelEdge: pixels) }
            }
        default:
            break
        }
        open(route)
    }

    /// From the page cached, its whole copy kept once queued so it opens whole
    func play(_ card: Card) {
        let generation = accountGeneration
        let edits = card.route.flatMap { pageEdits[$0] }
        Task {
            await player.play(card, page: cardPage(card), whole: { [self] whole in
                // Only over a copy still half-loaded, as one completed meanwhile may be newer, and for this account.
                // Unedited meanwhile too, as an uploaded artist's songs can be deleted while the rest loads
                guard generation == accountGeneration, let route = card.route, let kept = pageCache[route], kept.page.more != nil,
                      edits == pageEdits[route]
                else { return }
                pageCache[route]?.page = whole.keepingLibraryState(of: kept.page)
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
            if let kept = pageCache[route], kept.isFresh { return kept.page }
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

    /// How the account rated `track`: only the playing song's is known.
    func rating(of track: Track) -> Rating {
        isPlaying(track) ? player.rating : .none
    }

    /// `.none` removes either rating. The player says how it went and skips a disliked song that is playing.
    func rate(_ track: Track, _ requested: Rating) {
        player.rate(requested, track: track)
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

    /// A card drawn as it is sent, the lyric card's or Replay's
    func share(card: some View, title: String) {
        let renderer = ImageRenderer(content: card)
        renderer.scale = LyricCard.exportScale
        renderer.isOpaque = true
        guard let image = renderer.uiImage else { return }
        share(image, title: title)
    }

    /// Over whatever is in front, Now Playing's sheets too
    private func share(_ item: SharedItem) {
        guard var top = UIApplication.shared.activeWindow?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        // The open Duo's popover needs an anchor, iOS keeps it off the fold
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = top.view.bounds
            popover.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }
}

/// Gives the sheet its title, nonisolated as UIKit calls it on any thread
nonisolated private final class SharedItem: NSObject, UIActivityItemSource {
    /// A `URL` or a `UIImage`
    let item: Any
    let title: String

    init(item: Any, title: String) {
        self.item = item
        self.title = title
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { item }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        item
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = title
        if let url = item as? URL {
            metadata.originalURL = url
            metadata.url = url
        } else if let image = item as? UIImage {
            let provider = NSItemProvider(object: image)
            metadata.imageProvider = provider
            metadata.iconProvider = provider
        }
        return metadata
    }
}
