import SwiftUI
import YTMCore

/// The header's rename and delete, which ask first.
enum PlaylistDialog: Equatable {
    case rename, delete
    /// With how many extras were found
    case duplicates(Int)
}

extension EnvironmentValues {
    /// The page of the account's own playlist whose songs the rows are, which their menus remove and dragging
    /// moves; nil anywhere else, its other sections included.
    @Entry var ownPlaylist: PageModel?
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

/// Asks before the header's rename and delete; kept on the page, as the header may be built twice to fit.
struct PlaylistDialogs: ViewModifier {
    @Binding var dialog: PlaylistDialog?
    /// The rename's field, which starts from the name as it is.
    @Binding var name: String
    let title: String
    let model: PageModel?

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .alert("Rename playlist", isPresented: shown(.rename)) {
                TextField("Name", text: $name)
                    .onSubmit(rename)
                Button("Cancel", role: .cancel) {}
                Button("Save", action: rename)
            }
            .deleteAlert("Delete playlist", presenting: title, naming: { $0 }, isPresented: shown(.delete)) { _ in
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

    private func rename() {
        if let model { app.renamePlaylist(in: model, to: name) }
    }
}

extension View {
    /// Asks before a delete YouTube can't undo, `item` held while the alert closes
    func deleteAlert<T>(
        _ title: LocalizedStringResource, presenting item: T?, naming name: @escaping (T) -> String, isPresented: Binding<Bool>,
        delete: @escaping (T) -> Void
    ) -> some View {
        alert(Text(title), isPresented: isPresented, presenting: item) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { delete(item) }
        } message: { item in
            Text("Delete \u{201C}\(name(item))\u{201D}? This can't be undone.")
        }
    }
}

/// A song of the account's own playlist dragged onto another moves there, by system drag and drop, so the long press stays the menu's until the finger moves
/// A line marks where it lands, under the song dropped on when dragged down, over it when dragged up
struct EntryDrag: ViewModifier {
    let track: Track
    let index: Int

    @Environment(AppModel.self) private var app
    @Environment(\.ownPlaylist) private var model
    @Environment(\.theme) private var theme
    @Environment(\.trackSelection) private var selection
    @State private var targeted = false

    func body(content: Content) -> some View {
        // Still while picking, so a long press never drags
        if let model, let entry = track.setVideoId, selection?.isActive != true {
            content
                .onDrag {
                    model.dragged = entry
                    return NSItemProvider(object: entry as NSString)
                }
                .dropDestination(for: String.self) { entries, _ in
                    model.dragged = nil
                    // Text dragged in from elsewhere is no song of the page.
                    guard let dropped = entries.first, model.page?.headerTracks.contains(where: { $0.setVideoId == dropped }) == true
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
        guard let from = model.page?.headerTracks.firstIndex(where: { $0.setVideoId == model.dragged }), from != index
        else { return nil }
        return from < index ? .bottom : .top
    }
}
