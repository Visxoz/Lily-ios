import SwiftUI
import YTMCore

/// Files a playlist in one folder, out of any other
struct FolderPickerSheet: View {
    let card: Card

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        let current = app.folder(of: card)
        NavigationStack {
            PickerList {
                PickerRow(title: "New folder", new: true) {
                    name = ""
                    naming = true
                }
                ForEach(app.folders) { folder in
                    PickerRow(title: "\(folder.name)", tick: folder.id == current?.id ? "In this folder" : nil) { move(to: folder, from: current) }
                }
                if let current {
                    PickerRow(title: "Remove from \u{201C}\(current.name)\u{201D}") {
                        dismiss()
                        app.unfile(card)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sheetChrome("Move to folder", dismiss: dismiss, theme: theme)
            .nameAlert("New folder", field: "Name", isPresented: $naming, text: $name) {
                dismiss()
                app.newFolder(named: name, filing: card)
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func move(to folder: PlaylistFolder, from current: PlaylistFolder?) {
        dismiss()
        guard folder.id != current?.id else { return }
        app.file(card, in: folder.id)
        app.showToast("Moved to \u{201C}\(folder.name)\u{201D}")
    }
}

/// Beside Import, makes a folder or fills one, its own view so filing redraws it alone
struct FolderMenu: View {
    @Environment(AppModel.self) private var app
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        Menu {
            Button("New folder") {
                name = ""
                naming = true
            }
            if !app.folders.isEmpty {
                Section("Add playlists") {
                    ForEach(app.folders) { folder in
                        Button(folder.name) { app.sheet = .fillFolder(folder.id) }
                    }
                }
            }
        } label: {
            IconLabel(icon: .folder)
        }
        .accessibilityLabel("Folders")
        .nameAlert("New folder", field: "Name", isPresented: $naming, text: $name) { app.newFolder(named: name, filing: nil) }
    }
}

extension View {
    /// Asks a folder's or playlist's name, the confirm button and Return doing nothing while it is blank
    func nameAlert(
        _ title: LocalizedStringKey, field: LocalizedStringKey, isPresented: Binding<Bool>, text: Binding<String>,
        confirm: LocalizedStringKey = "Create", perform: @escaping () -> Void
    ) -> some View {
        alert(title, isPresented: isPresented) {
            let blank = { text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            TextField(field, text: text)
                .onSubmit { if !blank() { perform() } }
            Button("Cancel", role: .cancel) {}
            Button(confirm, action: perform)
                .disabled(blank())
        }
    }
}

/// Library's playlists, a tap filing one in the folder or taking it out, searchable for long libraries
struct FolderFillSheet: View {
    let id: UUID

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var playlists: [Card]?
    @State private var query = ""

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .sheetChrome("Add playlists", dismiss: dismiss, theme: theme)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        }
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let playlists {
            // Each filed playlist's folder, so one in another is named rather than moved unseen
            let homes = Dictionary(app.folders.flatMap { folder in folder.playlists.map { ($0.id, folder) } }, uniquingKeysWith: { first, _ in first })
            let shown = query.isEmpty ? playlists : playlists.filter { $0.title.localizedStandardContains(query) }
            PickerList {
                ForEach(shown) { card in
                    let home = homes[card.id]
                    let inFolder = home?.id == id
                    PickerRow(title: "\(card.title)", detail: inFolder ? nil : home?.name, tick: inFolder ? "In this folder" : nil) {
                        if inFolder { app.unfile(card) } else { app.file(card, in: id) }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
        } else {
            PickerBones()
        }
    }

    /// Library's whole list, as its own page holds it
    private func load() async {
        await app.loadOrDismiss(dismiss, failure: { "Couldn't load your playlists: \($0)" }) {
            let page = if let kept = app.keptPage(.libraryPlaylists) { kept.page } else { try await app.fetchPage(.libraryPlaylists) }
            playlists = page.cards.filter { $0.kind == .playlist }
        }
    }
}
