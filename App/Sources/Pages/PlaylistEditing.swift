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

/// A song of the account's own playlist dragged onto another moves there, by system drag and drop, so the long press stays the menu's until the finger moves
/// A line marks where it lands, under the song dropped on when dragged down, over it when dragged up
struct EntryDrag: ViewModifier {
    let track: Track
    let index: Int

    @Environment(AppModel.self) private var app
    @Environment(\.reorderPlaylist) private var model
    @Environment(\.theme) private var theme
    @Environment(\.trackSelection) private var selection
    @State private var targeted = false

    func body(content: Content) -> some View {
        // Still while picking, so a long press never drags, and only on unsorted own playlists
        if let model, let entry = track.setVideoId, selection?.isActive != true {
            content
                .onDrag {
                    model.dragged = entry
                    model.draggedIndex = index
                    return NSItemProvider(object: entry as NSString)
                }
                .dropDestination(for: String.self) { entries, _ in
                    let dragged = model.dragged
                    let draggedIndex = model.draggedIndex
                    model.dragged = nil
                    model.draggedIndex = nil
                    // Text dragged in from elsewhere is no song of the page.
                    guard let dropped = entries.first,
                          (dropped == dragged && draggedIndex != nil)
                              || model.page?.headerTracks.contains(where: { $0.setVideoId == dropped }) == true
                    else { return false }
                    app.moveInPlaylist(dropped, to: index, in: model)
                    return true
                } isTargeted: { targeted = $0 }
                .overlay {
                    if targeted, let edge = lineEdge(model) {
                        theme.accent.frame(height: 2).frame(maxHeight: .infinity, alignment: edge).accessibilityHidden(true)
                    }
                }
        } else {
            content
        }
    }

    /// Nil over the song dragged, which stays where it is.
    private func lineEdge(_ model: PageModel) -> Alignment? {
        guard let from = model.draggedIndex ?? model.page?.headerTracks.firstIndex(where: { $0.setVideoId == model.dragged }),
              from != index
        else { return nil }
        return from < index ? .bottom : .top
    }
}
