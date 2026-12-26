import Observation
import SwiftUI
import YTMCore

extension AppModel {
    /// Replaces `theme` only when its inputs change, so unrelated setting edits construct nothing
    func followTheme() async {
        let changes = Observations { [settings] in
            ThemeKey(look: settings.value.look, accent: settings.value.accent, artwork: self.artwork?.vivid, system: self.appearance)
        }
        var lastKey: ThemeKey?
        for await key in changes where key != lastKey {
            lastKey = key
            let next = Theme(look: key.look, accent: key.accent, artworkAccent: key.artwork, system: key.system)
            if next != theme { theme = next }
        }
    }

    /// Sampled from memory first, fetching over the wire only when Now Playing or the artwork accent needs it
    func followArtwork(of url: String?, fetch: Bool = true) async {
        guard url != artworkURL, !Task.isCancelled else { return }
        // Without artwork, the last song's colour would linger.
        guard let url else {
            clearArtwork()
            return
        }
        let image: CGImage?
        if let cached = ImagePipeline.shared.cachedImage(for: url, atLeast: ImagePipeline.smallEdge, orSmaller: true) {
            image = cached
        } else if fetch {
            image = await LyricCard.artwork(url)
        } else {
            clearArtwork()
            return
        }
        guard !Task.isCancelled else { return }
        guard let image else {
            if player.current?.thumbnail == url { clearArtwork() }
            return
        }
        let colours = await ArtworkColours.of(image)
        guard !Task.isCancelled, player.current?.thumbnail == url else { return }
        artworkURL = url
        if artwork != colours { artwork = colours }
    }

    private func clearArtwork() {
        artworkURL = nil
        if artwork != nil { artwork = nil }
    }

    /// Shrinks the artwork cache in the background, keeping the playing song's: after `trimArtworkAfter` while music
    /// plays, so a quick look elsewhere keeps Back's art, else at once, as a suspended app runs no timer.
    func hideArtwork(_ hidden: Bool) {
        artworkTrim.take()?.cancel()
        if !hidden {
            ImagePipeline.shared.setHidden(false)
            if widgetNeedsRefresh {
                widgetNeedsRefresh = false
                Task { await refreshWidgetConfiguration() }
            }
            return
        }
        widgetNeedsRefresh = true
        homeArtPrefetch.take()?.cancel()
        if !player.isPlaying {
            ImagePipeline.shared.setHidden(true, keeping: player.current?.thumbnail)
            // Free the warmed JS solver when backgrounded while paused
            YTMusic.evictSolver()
        } else {
            artworkTrim = Task {
                try? await Task.sleep(for: Self.trimArtworkAfter)
                guard !Task.isCancelled else { return }
                ImagePipeline.shared.setHidden(true, keeping: player.current?.thumbnail)
            }
        }
    }
}

private nonisolated struct ThemeKey: Equatable, Sendable {
    let look: Look
    let accent: Accent
    let artwork: RGB?
    let system: ColorScheme
}
