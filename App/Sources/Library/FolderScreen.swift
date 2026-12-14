import SwiftUI
import YTMCore

/// A folder's playlists, built on the phone
struct FolderScreen: View {
    let id: UUID

    @Environment(AppModel.self) private var app
    /// Deleted here, so the page leaving shows nothing rather than a missing folder
    @State private var deleted = false

    var body: some View {
        if let folder = app.folder(id) {
            content(folder)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        RenameDeleteMenu(
                            currentName: folder.name,
                            renameTitle: "Rename folder",
                            field: "Name",
                            deleteTitle: "Delete folder",
                            deleteMessage: "Delete \u{201C}\(folder.name)\u{201D}? Its playlists stay in your library.",
                            onRename: { app.renameFolder(id, to: $0) },
                            onDelete: {
                                deleted = true
                                app.deleteFolder(folder)
                            }
                        ) {
                            Button("Add playlists") { app.sheet = .fillFolder(id) }
                        } after: {
                            EmptyView()
                        }
                    }
                }
        } else if !deleted {
            // Signed out or into another account meanwhile
            PageStatus(phase: .empty("This folder isn't on this account."), tint: Theme.routeTint(.folder(id)))
        }
    }

    @ViewBuilder
    private func content(_ folder: PlaylistFolder) -> some View {
        let route = Route.folder(id)
        // Library's own cards are fresher than those kept on filing
        let library = (app.keptPage(.libraryPlaylists) ?? app.keptPage(.library))?.page
        let cards = library?.listed(folder.playlists) ?? folder.playlists
        if cards.isEmpty {
            PageStatus(phase: .empty("Add playlists from the menu above, or with Move to folder on any playlist."), tint: Theme.routeTint(route))
                .navigationTitle(folder.name)
        } else {
            let header = PageHeader(label: String(localized: "Folder"), title: folder.name, subtitle: folder.countLabel)
            LocalSortedPage(page: YTMusic.cardsPage(header, cards), route: route, sorts: LibrarySort.cardSorts)
        }
    }
}

/// Own view, so typing in the rename alert or opening delete never recomputes the page
struct RenameDeleteMenu<Before: View, After: View>: View {
    let currentName: String
    let renameTitle: LocalizedStringKey
    let field: LocalizedStringKey
    let deleteTitle: LocalizedStringKey
    let deleteMessage: LocalizedStringResource
    let onRename: (String) -> Void
    let onDelete: () -> Void
    @ViewBuilder let before: () -> Before
    @ViewBuilder let after: () -> After

    @State private var renaming = false
    @State private var deleting = false
    @State private var name = ""

    var body: some View {
        Menu {
            before()
            Button("Rename") {
                name = currentName
                renaming = true
            }
            after()
            Button(deleteTitle, role: .destructive) { deleting = true }
        } label: {
            Image(icon: .more)
        }
        .accessibilityLabel("More")
        .alert(renameTitle, isPresented: $renaming) {
            TextField(field, text: $name)
                .onSubmit { onRename(name) }
            Button("Cancel", role: .cancel) {}
            Button("Save") { onRename(name) }
        }
        .alert(deleteTitle, isPresented: $deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive, action: onDelete)
        } message: {
            Text(deleteMessage)
        }
    }
}

/// Library's folders, its own view so filing redraws this row alone
struct FoldersRow: View {
    /// While Library is searched, the folders found by index, nil for all of them
    var found: [Int]?

    @Environment(AppModel.self) private var app

    var body: some View {
        let folders = found.map { $0.compactMap { app.folders.indices.contains($0) ? app.folders[$0] : nil } } ?? app.folders
        if !folders.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: String(localized: "Folders"), more: nil)
                Carousel {
                    ForEach(folders) { folder in
                        IconTile(icon: .folder, title: folder.name, subtitle: folder.countLabel) { app.open(.folder(folder.id)) }
                    }
                }
            }
        }
    }
}

/// A card for something kept on the phone, an icon in place of art
struct IconTile: View {
    let icon: Icon
    let title: String
    let subtitle: String
    let action: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: Metrics.cardArtRadius)
                    .fill(theme.hover)
                    .frame(width: Metrics.cardWidth, height: Metrics.cardWidth)
                    .overlay { IconView(icon: icon, size: 48, colour: theme.accent) }
                    .padding(.bottom, 4)
                Text(title)
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(theme.text)
                Text(subtitle)
                    .scaledFont(13)
                    .foregroundStyle(theme.textSecondary)
            }
            .lineLimit(1)
            .frame(width: Metrics.cardWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.97))
    }
}
