import SwiftUI
import YTMCore
import YTMPlayback

/// Rows, the selection and each row's actions follow queue entries by ID, not place, so an open swipe or menu acts on
/// its own song however the queue moves. Equatable, so Now Playing redrawing runs the list over every entry only when
/// the queue or whether the panel is on screen has changed.
struct UpNextPanel: View, Equatable {
    /// Off screen, the list keeps the song playing at its top, ready for the swipe up.
    let isShown: Bool
    /// Beside the player, under the list rather than over it.
    let actionsBelow: Bool
    /// For a pull down past the top of the list.
    let close: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.isBackgrounded) private var isBackgrounded
    @State private var editMode = EditMode.inactive
    @State private var selection = Set<Queue<Track>.Entry.ID>()

    /// `close` is left out: each one the screen makes only sets its own state, so an older copy does the same.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isShown == rhs.isShown && lhs.actionsBelow == rhs.actionsBelow
    }

    var body: some View {
        let queue = app.player.queue
        let guest: Jam? = app.player.jam.flatMap { $0.isHost ? nil : $0 }
        let header = UpNextHeader(
            count: guest?.queue.count ?? queue.count, editing: editing && guest == nil, selectedCount: selection.count,
            playlist: app.isSignedIn ? app.player.queuePlaylist : nil,
            playNext: { playNext(selection) }, remove: { remove(selection) }, done: stopSelecting,
            select: { editMode = .active }, clear: clearUpcoming
        )
        VStack(spacing: 0) {
            if !actionsBelow { header }
            // Only the list fades, not the actions
            if let guest {
                guestList(guest).mask(SidePanel.fade)
            } else {
                list(queue).mask(SidePanel.fade)
            }
            if actionsBelow { header }
        }
        .onChange(of: guest != nil) { stopSelecting() }
        // Picks stay with their entries through an edit, a new queue lets them go
        .onChange(of: queue.revision) {
            guard !selection.isEmpty else { return }
            selection.formIntersection(app.player.queue.entries.lazy.map(\.id))
        }
    }

    private var editing: Bool { editMode.isEditing }

    private func clearUpcoming() {
        if let taken = app.player.clearUpcoming() { offerUndo("Queue cleared", taken) }
    }

    private var rowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: NowPlayingScreen.padding - 8, bottom: 0, trailing: NowPlayingScreen.padding - 8)
    }

    private func guestList(_ jam: Jam) -> some View {
        let visible = isShown && !isBackgrounded
        let editable = jam.status == .connected && jam.permissions.contains(.edit)
        let upcoming = editable ? Set(jam.queue.drop { $0.entryID != jam.entryID }.dropFirst().map(\.entryID)) : []
        return scrolling(to: jam.entryID) {
            List {
                ForEach(jam.queue, id: \.entryID) { entry in
                    let current = jam.entryID == entry.entryID
                    Button {
                        guard let entries = app.player.jam?.queue,
                              let index = entries.firstIndex(where: { $0.entryID == entry.entryID }) else { return }
                        app.player.jump(to: index)
                    } label: {
                        QueueRow(entry: entry, thumbnail: visible ? jam.thumbnail(for: entry) : nil, current: current, cachedOnly: !isShown)
                    }
                    .disabled(current || jam.status != .connected || !jam.permissions.contains(.control))
                    .buttonStyle(RowPress())
                    .ignoresSidewaysTaps()
                    .listRowInsets(rowInsets)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .moveDisabled(!upcoming.contains(entry.entryID))
                    .swipeActions(edge: .trailing) {
                        if upcoming.contains(entry.entryID) {
                            // Not destructive, as that takes the row away before the host has agreed
                            Button("Remove") { app.player.removeJamSong(entry.entryID) }
                                .tint(theme.error)
                        }
                    }
                }
                .onMove(perform: editable ? { move(in: jam, from: $0, to: $1) } : nil)
            }
        }
        .modifier(JamCovers(onHost: false, isShown: isShown))
    }

    /// Asks for the song to go after the row above where it was dropped, never above the one playing
    private func move(in jam: Jam, from offsets: IndexSet, to destination: Int) {
        let places = jam.queue.indices
        // The host can move on or change the queue during a drag
        guard let from = offsets.first, let current = jam.queue.firstIndex(where: { $0.entryID == jam.entryID }),
              from > current, places.contains(from) else { return }
        let above = max(destination - 1, current)
        guard places.contains(above), above != from, above != from - 1 else { return }
        app.player.moveJamSong(jam.queue[from].entryID, after: jam.queue[above].entryID)
    }

    private func list(_ queue: Queue<Track>) -> some View {
        let currentId = queue.currentIndex.map { queue.entries[$0].id }
        let nextId = queue.currentIndex.map { $0 + 1 }.flatMap { queue.entries.indices.contains($0) ? queue.entries[$0].id : nil }
        return scrolling(to: currentId) {
            List(selection: $selection) {
                ForEach(queue.entries) { entry in
                    row(entry, current: entry.id == currentId, next: entry.id == nextId)
                }
                .onMove { app.player.moveQueue(fromOffsets: $0, toOffset: $1) }
            }
            .environment(\.editMode, $editMode)
        }
    }

    private func scrolling<ID: Hashable, Content: View>(to current: ID?, @ViewBuilder content: () -> Content) -> some View {
        let list = content()
        return ScrollViewReader { proxy in
            list
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, Theme.queueRow)
                .closesPulledPastTop(close)
                .onAppear {
                    if let current { proxy.scrollTo(current, anchor: .top) }
                }
                // Only follow the playing row while the user's away from the list
                .onChange(of: isShown ? nil : current) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
        }
    }

    private func row(_ entry: Queue<Track>.Entry, current: Bool, next: Bool) -> some View {
        UpNextRowContent(
            track: entry.item, current: current, recommended: entry.isRecommended,
            showsHeading: next && entry.isQueued, editing: editing, cachedOnly: !isShown
        ) {
            if let index = app.player.queue.entries.firstIndex(where: { $0.id == entry.id }) {
                app.player.jump(to: index)
            }
        }
        .equatable()
        // Inset so the artwork lines up with the header, inside its own 8 points.
        .listRowInsets(rowInsets)
        .listRowBackground(selection.contains(entry.id) ? theme.hover : Color.clear)
        .listRowSeparator(.hidden)
        .swipeActions(edge: .trailing) {
            if !current {
                Button("Remove", role: .destructive) { remove([entry.id]) }
            }
        }
        // Not on the song already next, which wouldn't move
        .swipeActions(edge: .leading) {
            if !current && !next {
                Button {
                    playNext([entry.id])
                } label: {
                    Label { Text("Play next") } icon: { Image(icon: .next) }
                }
                .tint(theme.accent)
            }
        }
        .contextMenu {
            Button("Play next") { playNext([entry.id]) }
                .disabled(current)
            Button("Remove from queue") { remove([entry.id]) }
                .disabled(current)
            TrackDownloadItem(track: entry.item)
            SourceLinks(track: entry.item)
            LinkItems(link: entry.item.link, title: entry.item.title)
            if let artist = entry.item.artists.first { BlockItem(artist: artist) }
            TrackLibraryMenu(track: entry.item)
        }
    }

    private func playNext(_ ids: Set<Queue<Track>.Entry.ID>) {
        app.player.playNext(queueOffsets: offsets(ids))
    }

    private func remove(_ ids: Set<Queue<Track>.Entry.ID>) {
        guard let taken = app.player.removeFromQueue(atOffsets: offsets(ids)) else { return }
        offerUndo("Removed \(taken.count) songs from the queue", taken)
    }

    private func offerUndo(_ message: LocalizedStringResource, _ taken: Queue<Track>.Taken) {
        app.showToast(message) { [app] in
            if !app.player.putBack(taken) { app.showToast("The queue has changed, so that can't be undone") }
        }
    }

    /// Where the entries `ids` sit now, worked out only as an action runs; none for entries gone meanwhile.
    private func offsets(_ ids: Set<Queue<Track>.Entry.ID>) -> IndexSet {
        let entries = app.player.queue.entries
        return IndexSet(entries.indices.filter { ids.contains(entries[$0].id) })
    }

    private func stopSelecting() {
        editMode = .inactive
        selection.removeAll()
    }
}

private struct UpNextHeader: View {
    let count: Int
    let editing: Bool
    let selectedCount: Int
    let playlist: PlayerController.QueuePlaylist?
    let playNext: () -> Void
    let remove: () -> Void
    let done: () -> Void
    let select: () -> Void
    let clear: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let selected: LocalizedStringKey? = editing && selectedCount > 0 ? "\(selectedCount) selected" : nil
        // Count alone when the name won't fit
        ViewThatFits(in: .horizontal) {
            row(selected ?? "Queue  •  \(count) songs")
            row(selected ?? "\(count) songs")
        }
        .frame(height: 44)
        .padding(.horizontal, NowPlayingScreen.padding)
        .animation(Theme.fast, value: editing)
    }

    private func row(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .scaledFont(15, weight: .bold)
                .foregroundStyle(theme.text)
                .lineLimit(1)
                // Count first, actions shrink
                .layoutPriority(1)
            Spacer()
            if editing {
                Group {
                    PanelAction(title: "Play next", action: playNext)
                    PanelAction(title: "Remove", action: remove)
                }
                .disabled(selectedCount == 0)
                IconButton(icon: .close, size: 28, iconSize: 16, action: done)
                    .accessibilityLabel("Done selecting")
            } else {
                if let playlist {
                    PanelAction(title: "Save") {
                        app.savePlaylist { [player = app.player] in await player.saveQueueAsPlaylist(playlist) }
                    }
                }
                if count > 1, app.player.jam?.isHost != false {
                    PanelAction(title: "Select", action: select)
                    PanelAction(title: "Clear", action: clear)
                }
            }
        }
    }
}

/// Equatable so skips and selection edits redraw only the affected rows
private struct UpNextRowContent: View, Equatable {
    let track: Track
    let current: Bool
    let recommended: Bool
    let showsHeading: Bool
    let editing: Bool
    let cachedOnly: Bool
    let jump: () -> Void

    @Environment(\.theme) private var theme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.track == rhs.track && lhs.current == rhs.current && lhs.recommended == rhs.recommended
            && lhs.showsHeading == rhs.showsHeading && lhs.editing == rhs.editing && lhs.cachedOnly == rhs.cachedOnly
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Songs the user queued right under the one playing get a heading
            if showsHeading {
                Text("Next in queue")
                    .scaledFont(13, weight: .bold)
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.top, 10)
                    .accessibilityAddTraits(.isHeader)
            }
            Button(action: jump) {
                QueueRow(track: track, current: current, recommended: recommended, cachedOnly: cachedOnly)
            }
            .buttonStyle(RowPress())
            .ignoresSidewaysTaps()
            // While selecting, a tap picks the row, which the list does
            .allowsHitTesting(!editing)
        }
    }
}

private struct PanelAction: View {
    let title: LocalizedStringResource
    let action: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(plain: title)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(isEnabled ? theme.textSecondary : theme.textDim)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.95))
    }
}
