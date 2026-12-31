import SwiftUI
import YTMCore

/// The header's edit and delete, which ask first.
enum PlaylistDialog: Equatable {
    case edit, delete
    /// With how many extras were found
    case duplicates(Int)
}

extension EnvironmentValues {
    /// The page of the account's own playlist whose songs the rows are, which their menus remove, nil anywhere else
    @Entry var ownPlaylist: PageModel?
    /// The unsorted own playlist whose rows can be dragged to reorder, nil elsewhere so rows skip sort checks
    @Entry var reorderPlaylist: PageModel?
    /// The same for a playlist on the phone
    @Entry var reorderLocal: LocalReorder?
}

/// A playlist whose rows can be dragged, holding the one dragged so the rows it passes over know where it came from
@MainActor protocol Reorderable: AnyObject {
    var dragged: String? { get set }
    var draggedIndex: Int? { get set }
    /// What names `track` in the playlist, nil when it can't be moved
    func entry(of track: Track) -> String?
    func place(of entry: String, in app: AppModel) -> Int?
    func move(_ entry: String, to index: Int, in app: AppModel)
}

extension PageModel: Reorderable {
    func entry(of track: Track) -> String? { track.setVideoId }

    func place(of entry: String, in app: AppModel) -> Int? {
        page?.headerTracks.firstIndex { $0.setVideoId == entry }
    }

    func move(_ entry: String, to index: Int, in app: AppModel) {
        app.moveInPlaylist(entry, to: index, in: self)
    }
}

/// A playlist on the phone holds each song once, so its ID names it
final class LocalReorder: Reorderable {
    let id: UUID
    var dragged: String?
    var draggedIndex: Int?

    init(_ id: UUID) {
        self.id = id
    }

    func entry(of track: Track) -> String? { track.id }

    func place(of entry: String, in app: AppModel) -> Int? {
        app.locals.library.playlist(id)?.tracks.firstIndex { $0.id == entry }
    }

    func move(_ entry: String, to index: Int, in app: AppModel) {
        app.locals.edit { $0.move(entry, to: index, in: id) }
    }
}

extension PlaylistPrivacy {
    var title: LocalizedStringResource {
        switch self {
        case .public: "Public"
        case .unlisted: "Unlisted"
        case .private: "Private"
        }
    }
}

/// Asks before the header's edit and delete, kept on the page as the header may be built twice to fit
struct PlaylistDialogs: ViewModifier {
    @Binding var dialog: PlaylistDialog?
    /// The edit's fields, which start from the name and description as they are.
    @Binding var name: String
    @Binding var description: String
    let title: String
    let model: PageModel?

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .alert("Edit playlist", isPresented: shown(.edit)) {
                TextField("Name", text: $name)
                    .onSubmit(save)
                TextField("Description", text: $description)
                    .onSubmit(save)
                Button("Cancel", role: .cancel) {}
                Button("Save", action: save)
            }
            .deleteAlert("Delete playlist", presenting: title, naming: { $0 }, isPresented: shown(.delete), warns: false) { _ in
                if let model { app.deletePlaylist(in: model) }
            }
            .alert("Remove duplicates", isPresented: shown(.duplicates(duplicates ?? 0)), presenting: duplicates) { _ in
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    if let model { app.removeDuplicates(in: model) }
                }
            } message: { count in
                Text("Remove \(count) later copies of songs already in the playlist? The first of each stays.")
            }
    }

    private var duplicates: Int? {
        if case .duplicates(let count) = dialog { count } else { nil }
    }

    private func shown(_ which: PlaylistDialog) -> Binding<Bool> {
        Binding(get: { dialog == which }, set: { if !$0, dialog == which { dialog = nil } })
    }

    private func save() {
        if let model { app.editPlaylistDetails(in: model, name: name, description: description) }
    }
}

extension View {
    /// Asks before a delete, `item` held while the alert closes, `warns` for one with no Undo
    func deleteAlert<T>(
        _ title: LocalizedStringResource, presenting item: T?, naming name: @escaping (T) -> String, isPresented: Binding<Bool>,
        warns: Bool = true, delete: @escaping (T) -> Void
    ) -> some View {
        alert(Text(title), isPresented: isPresented, presenting: item) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { delete(item) }
        } message: { item in
            warns ? Text("Delete \u{201C}\(name(item))\u{201D}? This can't be undone.") : Text("Delete \u{201C}\(name(item))\u{201D}?")
        }
    }
}

/// A song of the listener's own playlist dragged onto another moves there, by system drag and drop, so the long press stays the menu's until the finger moves
/// A line marks where it lands, under the song dropped on when dragged down, over it when dragged up
struct EntryDrag: ViewModifier {
    let track: Track
    let index: Int

    @Environment(AppModel.self) private var app
    @Environment(\.reorderPlaylist) private var ownPlaylist
    @Environment(\.reorderLocal) private var localPlaylist
    @Environment(\.theme) private var theme
    @Environment(\.trackSelection) private var selection
    @State private var targeted = false

    func body(content: Content) -> some View {
        // Still while picking, so a long press never drags, and only on unsorted own playlists
        let playlist: (any Reorderable)? = ownPlaylist ?? localPlaylist
        if let playlist, let entry = playlist.entry(of: track), selection?.isActive != true {
            content
                .onDrag {
                    playlist.dragged = entry
                    playlist.draggedIndex = index
                    return NSItemProvider(object: entry as NSString)
                }
                .dropDestination(for: String.self) { entries, _ in
                    let dragged = playlist.dragged
                    let draggedIndex = playlist.draggedIndex
                    playlist.dragged = nil
                    playlist.draggedIndex = nil
                    // Text dragged in from elsewhere is no song of the page.
                    guard let dropped = entries.first,
                          (dropped == dragged && draggedIndex != nil)
                              || playlist.place(of: dropped, in: app) != nil
                    else { return false }
                    playlist.move(dropped, to: index, in: app)
                    return true
                } isTargeted: { targeted = $0 }
                .overlay {
                    if targeted, let edge = lineEdge(playlist) {
                        theme.accent.frame(height: 2).frame(maxHeight: .infinity, alignment: edge).accessibilityHidden(true)
                    }
                }
                .accessibilityAction(named: "Move up") { if index > 0 { playlist.move(entry, to: index - 1, in: app) } }
                .accessibilityAction(named: "Move down") { playlist.move(entry, to: index + 1, in: app) }
        } else {
            content
        }
    }

    /// Nil over the song dragged, which stays where it is.
    private func lineEdge(_ playlist: any Reorderable) -> Alignment? {
        guard let from = playlist.draggedIndex ?? playlist.dragged.flatMap({ playlist.place(of: $0, in: app) }),
              from != index
        else { return nil }
        return from < index ? .bottom : .top
    }
}
