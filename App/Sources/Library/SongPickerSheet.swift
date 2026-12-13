import SwiftUI
import YTMCore

/// An imported song picked by hand, so unlike a found one its length may differ from the import's
struct SongPickerSheet: View {
    /// As the import has it, its length shown only when known
    let file: Track
    let pick: (Track) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var query: String
    /// Bumped by each search and Try again
    @State private var searches = 0
    @State private var results: Result<[Track], any Error>?

    init(file: Track, pick: @escaping (Track) -> Void) {
        self.file = file
        self.pick = pick
        _query = State(initialValue: [file.title, file.artistNames].filter { !$0.isEmpty }.joined(separator: " "))
    }

    var body: some View {
        NavigationStack {
            content
                .sheetChrome("Choose a song", dismiss: dismiss, theme: theme)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
                .onSubmit(of: .search) { if !trimmed.isEmpty { searches += 1 } }
        }
        .task(id: searches) { await search() }
    }

    @ViewBuilder
    private var content: some View {
        switch results {
        case .success(let songs):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let length = file.duration.map(Formatting.duration) {
                        Text("The song to match is \(length) long.")
                            .settingNote()
                            .padding(.horizontal, Metrics.pagePadding)
                            .padding(.vertical, 12)
                    }
                    ForEach(songs.indices, id: \.self) { index in
                        Button {
                            pick(songs[index])
                            dismiss()
                        } label: {
                            TrackRowLabel(track: songs[index], number: index + 1, numbered: false)
                                .padding(.horizontal, Metrics.pagePadding)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPress())
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
        case .failure(let error):
            // Not PageStatus, whose Go to downloads would close the import
            VStack(spacing: 20) {
                Text(sentence(for: error))
                    .scaledFont(15)
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
                PillButton(title: "Try again", primary: true) { searches += 1 }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case nil:
            PageSkeleton(route: .search(query, .songs))
        }
    }

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func search() async {
        let query = trimmed
        guard !query.isEmpty else {
            results = .success([])
            return
        }
        results = nil
        do {
            let page = try await app.api.page(.search(query, .songs))
            guard !Task.isCancelled else { return }
            let songs = page.sections.flatMap { section -> [Track] in
                if case .tracks(let songs) = section { songs.tracks } else { [] }
            }
            // Worded as YouTube's own answer without a shelf
            results = songs.isEmpty ? .failure(YTMError(.notFound, String(localized: "No songs for \u{201C}\(query)\u{201D}"))) : .success(songs)
        } catch {
            // Unless closed or searched again
            if !Task.isCancelled { results = .failure(error) }
        }
    }
}
