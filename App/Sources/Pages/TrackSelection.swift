import SwiftUI
import YTMCore

/// Songs picked on a page to act on in one go, keyed by playlist entry so copies of a song stay apart
@Observable final class TrackSelection {
    private(set) var isActive = false
    private var keys: Set<String> = []

    func start(with track: Track) {
        keys = [Self.key(track)]
        isActive = true
    }

    func toggle(_ track: Track) {
        let key = Self.key(track)
        if keys.remove(key) == nil { keys.insert(key) }
    }

    func contains(_ track: Track) -> Bool {
        keys.contains(Self.key(track))
    }

    func end() {
        isActive = false
        keys.removeAll()
    }

    /// The picks the page still shows, in its order and each once, so a refresh or an edit never acts on a gone row
    func tracks(in page: Page) -> [Track] {
        guard !keys.isEmpty else { return [] }
        var seen = Set<String>()
        var picked: [Track] = []
        for case .tracks(let section) in page.sections {
            for track in section.tracks {
                let key = Self.key(track)
                if keys.contains(key), seen.insert(key).inserted { picked.append(track) }
            }
        }
        return picked
    }

    /// False with no songs, as a search may find none
    func allPicked(in page: Page) -> Bool {
        var any = false
        for case .tracks(let section) in page.sections {
            for track in section.tracks {
                guard keys.contains(Self.key(track)) else { return false }
                any = true
            }
        }
        return any
    }

    /// Picks every song the page shows, or drops them once all are, in one change so the rows redraw once. Picks a
    /// search hides stay
    func toggleAll(in page: Page) {
        let all = Self.keys(in: page)
        keys = all.isSubset(of: keys) ? keys.subtracting(all) : keys.union(all)
    }

    private static func keys(in page: Page) -> Set<String> {
        var all = Set<String>()
        for case .tracks(let section) in page.sections {
            for track in section.tracks { all.insert(key(track)) }
        }
        return all
    }

    private static func key(_ track: Track) -> String {
        track.setVideoId ?? track.id
    }
}

extension EnvironmentValues {
    /// The picks of the page, nil where songs are never picked
    @Entry var trackSelection: TrackSelection?
}

/// Starts picking from this song
struct SelectItem: View {
    let track: Track

    @Environment(\.trackSelection) private var selection

    var body: some View {
        if let selection {
            Button("Select") { selection.start(with: track) }
        }
    }
}

/// In place of the song number while picking
struct PickMark: View {
    let picked: Bool

    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            if picked {
                Circle().fill(theme.accent)
                IconView(icon: .check, size: 14, colour: theme.onColour)
            } else {
                Circle().strokeBorder(theme.textDim, lineWidth: 1.5)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// Actions for the picks at the foot of the page, its own view so a pick redraws only this and the rows
struct SelectionBar: View {
    let page: Page
    /// Nil while nothing is searched
    let matches: RowMatches?
    let route: Route
    let model: PageModel?
    let selection: TrackSelection

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.localPlaylist) private var localPlaylist
    /// A remove waiting on its confirm, as a bulk one is hard to put back
    @State private var removing: Removal?

    private struct Removal {
        let question: LocalizedStringResource
        let run: () -> Void
    }

    var body: some View {
        if selection.isActive {
            let tracks = selection.tracks(in: page)
            HStack(spacing: 0) {
                IconButton(icon: .close, size: 44, iconSize: 18) { selection.end() }
                    .accessibilityLabel("Done selecting")
                Text("\(tracks.count) selected")
                    .scaledFont(15, weight: .bold)
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Queueing lives here so the count keeps its room on a 375 pt iPhone
                Menu {
                    Group {
                        Button("Play") {
                            app.player.play(tracks)
                            selection.end()
                        }
                        Button("Shuffle") {
                            app.player.play(tracks, shuffle: true)
                            selection.end()
                        }
                        Button("Play next") {
                            app.player.playNext(tracks)
                            selection.end()
                        }
                        Button("Add to queue") {
                            app.player.addToQueue(tracks)
                            selection.end()
                        }
                    }
                    .disabled(tracks.isEmpty)
                    Divider()
                    Button { selection.toggleAll(in: shown) } label: {
                        Text(plain: selection.allPicked(in: shown) ? "Deselect all" : "Select all")
                    }
                } label: {
                    IconLabel(icon: .more, size: 44, iconSize: 22)
                }
                .accessibilityLabel("More options")
                Group {
                    SelectionDownloadButton(route: route, tracks: tracks, selection: selection) { question, run in
                        removing = Removal(question: question, run: run)
                    }
                    action(.saveToPlaylist, "Save to playlist") { app.addToPlaylist(tracks) }
                    if let removal = playlistRemoval(tracks) {
                        action(.delete, "Remove from playlist", asking: "Remove \(removal.count) songs from the playlist?", run: removal.run)
                            .disabled(removal.count == 0)
                    }
                }
                .disabled(tracks.isEmpty)
            }
            .padding(.horizontal, 6)
            .glassEffect(.regular, in: Capsule())
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.bottom, 8)
            .confirmationDialog(
                Text(plain: removing?.question ?? ""), isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } },
                titleVisibility: .visible, presenting: removing
            ) { removal in
                Button("Remove", role: .destructive) {
                    removal.run()
                    selection.end()
                }
            }
        }
    }

    /// The page's songs as a search leaves them, so Select all never picks one out of sight
    private var shown: Page {
        guard let matches else { return page }
        var shown = page
        shown.sections = page.sections.indices.compactMap { index in
            guard case .tracks(var section) = page.sections[index] else { return nil }
            section.tracks = matches.rows(index, in: page.sections).map { section.tracks[$0] }
            return .tracks(section)
        }
        return shown
    }

    /// The account's own playlist or one on the phone, nil on other pages
    private func playlistRemoval(_ tracks: [Track]) -> (count: Int, run: () -> Void)? {
        if let model, app.ownPlaylist(model) != nil {
            guard !tracks.isEmpty else { return (0, {}) }
            // The playlist's own entries, never its suggestions
            let removable = page.sections.count == 1
                ? tracks.filter { $0.setVideoId != nil }
                : page.headerTracks.filter { $0.setVideoId != nil && selection.contains($0) }
            return (removable.count, { app.removeFromPlaylist(removable, in: model) })
        }
        guard let localPlaylist else { return nil }
        return (tracks.count, { app.removeLocally(tracks, from: localPlaylist) })
    }

    /// Each acts once, after asking first when given a question, then picking ends
    private func action(
        _ icon: Icon, _ label: LocalizedStringResource, asking question: LocalizedStringResource? = nil, run: @escaping () -> Void
    ) -> some View {
        IconButton(icon: icon, size: 44, iconSize: 22) {
            if let question {
                removing = Removal(question: question, run: run)
            } else {
                run()
                selection.end()
            }
        }
        .accessibilityLabel(Text(plain: label))
    }
}

/// Apart so download updates redraw only this button rather than rescanning every row in `SelectionBar`
private struct SelectionDownloadButton: View {
    let route: Route
    let tracks: [Track]
    let selection: TrackSelection
    let ask: (LocalizedStringResource, @escaping () -> Void) -> Void

    @Environment(AppModel.self) private var app

    var body: some View {
        let downloads = app.player.downloads
        if route == .downloads {
            // Songs an album or playlist holds go with it, not on their own
            let removable = tracks.filter { downloads.canRemove($0.id) }
            IconButton(icon: .delete, size: 44, iconSize: 22) {
                ask("Remove \(removable.count) downloads?") { downloads.remove(removable) }
            }
            .accessibilityLabel("Remove download")
            .disabled(removable.isEmpty)
        } else {
            let wanted = tracks.filter { downloads.offersDownload($0.id) }
            IconButton(icon: .download, size: 44, iconSize: 22) {
                downloads.download(wanted)
                selection.end()
            }
            .accessibilityLabel("Download")
            .disabled(wanted.isEmpty)
        }
    }
}
