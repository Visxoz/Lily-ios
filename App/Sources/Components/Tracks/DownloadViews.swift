import SwiftUI
import YTMCore
import YTMPlayback

/// Its own view, so download progress redraws the badge rather than the whole row.
struct DownloadBadge: View {
    let videoId: String

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.downloadsSection) private var section

    var body: some View {
        if app.player.files.holds(videoId) {
            IconView(icon: .note, size: 14, colour: theme.textSecondary)
                .accessibilityLabel("Your file")
        } else if section == .failed, let reason = app.player.downloads.failure(of: videoId) {
            // Ahead of the byline, the way an episode's date is
            Text(verbatim: "\(reason) •")
                .scaledFont(13, weight: .medium)
                .foregroundStyle(theme.accent)
                .accessibilityLabel(reason)
        } else {
            badge
        }
    }

    @ViewBuilder private var badge: some View {
        switch app.player.downloads.state(of: videoId) {
        case .none, .incomplete:
            EmptyView()
        case .waiting:
            ProgressRing(fraction: 0, size: 14)
        case .downloading(let fraction):
            ProgressRing(fraction: fraction, size: 14)
        case .downloaded:
            IconView(icon: .downloaded, size: 14, colour: theme.textSecondary)
                .accessibilityLabel("Downloaded")
        }
    }
}

struct ProgressRing: View {
    private static let percentFormat = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0)).rounded(rule: .down)

    let fraction: Double
    let size: CGFloat
    /// Nil for a download's
    var label: Text?

    @Environment(\.theme) private var theme

    var body: some View {
        let line = size / 7
        ZStack {
            Circle()
                .stroke(theme.ink.opacity(0.15), lineWidth: line)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(theme.accent, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(Theme.normal, value: fraction)
        }
        .padding(line / 2)
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(label ?? (fraction > 0 ? Text("Downloading, \(fraction, format: Self.percentFormat)") : Text("Waiting to download")))
    }
}

/// The download buttons' face, the ring just inside the icon.
private struct DownloadStateIcon: View {
    let state: DownloadState
    let size: CGFloat
    let frame: CGFloat

    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            switch state {
            case .none: IconView(icon: .download, size: size, colour: theme.textSecondary)
            case .waiting: ProgressRing(fraction: 0, size: size - 2)
            case .downloading(let fraction): ProgressRing(fraction: fraction, size: size - 2)
            case .downloaded: IconView(icon: .downloaded, size: size, colour: theme.accent)
            // Greyed, as some songs couldn't download
            case .incomplete: IconView(icon: .downloaded, size: size, colour: theme.textSecondary)
            }
        }
        .frame(width: frame, height: frame)
        .contentShape(Circle())
    }
}

struct DownloadButton: View {
    let route: Route
    let page: Page

    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        let downloads = app.player.downloads
        let state = downloads.state(of: route)
        Button {
            if state == .none {
                Task { await downloads.download(page, from: route) }
            } else {
                confirming = true
            }
        } label: {
            DownloadStateIcon(state: state, size: 24, frame: 44)
        }
        .buttonStyle(.icon)
        .accessibilityLabel(state == .none ? "Download" : "Remove download")
        .confirmationDialog("Remove this download?", isPresented: $confirming, titleVisibility: .visible) {
            Button(state == .downloaded || state == .incomplete ? "Remove download" : "Stop downloading", role: .destructive) {
                downloads.remove(route)
            }
        } message: {
            if state == .incomplete {
                Text("Some songs couldn't download and will be tried again later. Songs also downloaded on their own stay.")
            } else {
                Text("Songs also downloaded on their own stay.")
            }
        }
    }
}

/// Now Playing's, beside the ratings. It never removes: that is in the menu, so a stray tap can't lose the file.
struct TrackDownloadButton: View {
    let track: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        let downloads = app.player.downloads
        let yours = app.player.files.holds(track.id)
        let state = yours ? .downloaded : downloads.state(of: track.id)
        Button {
            switch state {
            case .none: downloads.download(track)
            case .waiting, .downloading: app.showToast("Already downloading")
            case .downloaded, .incomplete: app.showToast(yours ? "It plays from your file" : "Already downloaded")
            }
        } label: {
            DownloadStateIcon(state: state, size: 22, frame: 40)
        }
        .buttonStyle(.icon)
        .accessibilityLabel(Text(plain: yours ? "Your file" : label(state)))
    }

    private func label(_ state: DownloadState) -> LocalizedStringResource {
        switch state {
        case .none: "Download"
        case .waiting, .downloading: "Downloading"
        case .downloaded, .incomplete: "Downloaded"
        }
    }
}

/// Remove download is left out while a downloaded album or playlist still holds the song.
struct TrackDownloadItem: View {
    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.downloadsSection) private var section

    var body: some View {
        let (downloads, files) = (app.player.downloads, app.player.files)
        if files.has(track.id) {
            Button("Remove file", role: .destructive) { files.remove(track.id) }
        }
        // A file playing stands in for a download, one wanted all the same can still be removed. Only a failed song offers both.
        if downloads.offersDownload(track.id) {
            Button(downloads.failure(of: track.id) == nil ? "Download" : "Retry download") { downloads.download(track) }
        }
        if downloads.canRemove(track.id) {
            Button("Remove download", role: .destructive) { downloads.remove(track) }
        }
        if section == .failed {
            Button("Clear, try again later") { downloads.clearFailure(of: track.id) }
        }
        // The playing song may be reading its copy
        if section == .saved, !app.isPlaying(track) {
            Button("Remove from saved", role: .destructive) { app.player.removeSaved(track) }
        }
    }
}

/// The Downloads page's sections whose rows get actions of their own
enum DownloadsSection {
    case failed, saved

    init?(_ section: YTMCore.Section) {
        switch section.title {
        case Downloads.failedTitle: self = .failed
        case Downloads.savedTitle: self = .saved
        default: return nil
        }
    }
}

extension EnvironmentValues {
    @Entry var downloadsSection: DownloadsSection?
}

struct CardDownloadItem: View {
    let card: Card

    @Environment(AppModel.self) private var app

    var body: some View {
        if let track = card.track {
            TrackDownloadItem(track: track)
        } else if let route = card.route, Downloads.isDownloadable(route) {
            let downloads = app.player.downloads
            if downloads.state(of: route) == .none {
                Button("Download") { Task { await downloads.download(card) } }
            } else {
                Button("Remove download", role: .destructive) { downloads.remove(route) }
            }
        }
    }
}
