import SwiftUI
import YTMCore

/// Lyrics found by names typed in, for songs the sites file under other names
struct LyricsSearchSheet: View {
    private struct Query: Equatable {
        var title: String
        var artist: String
        /// Bumped by each search and Try again
        var count = 0
    }

    let pick: (LyricsSearch.Result) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var query: Query
    @State private var results: Result<[LyricsSearch.Result], any Error>?

    /// Starts from `song`'s names as the sites file them
    init(song: Track, pick: @escaping (LyricsSearch.Result) -> Void) {
        self.pick = pick
        let names = LyricsSearch.names(of: song)
        _query = State(initialValue: Query(title: names.title, artist: names.artist))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                LyricsSearchFields(initialTitle: query.title, initialArtist: query.artist) { title, artist in
                    query = Query(title: title, artist: artist, count: query.count + 1)
                }
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .sheetChrome("Search for lyrics", dismiss: dismiss, theme: theme)
        }
        // Cancelled by the next search or by closing, so only the latest answer lands
        .task(id: query) { await search(query) }
    }

    @ViewBuilder
    private var content: some View {
        switch results {
        case .success(let found) where found.isEmpty:
            Text("No lyrics found")
                .scaledFont(15)
                .foregroundStyle(theme.textSecondary)
        case .success(let found):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(found) { result in
                        Button {
                            pick(result)
                            dismiss()
                        } label: {
                            row(result)
                        }
                        .buttonStyle(RowPress())
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
        case .failure(let error):
            RetryStatus(error: error) { query.count += 1 }
        case nil:
            Spinner(size: 32)
        }
    }

    private func row(_ result: LyricsSearch.Result) -> some View {
        let kind = result.lyrics.isSynced ? String(localized: "Synced") : String(localized: "Plain")
        let detail = [result.source.name, kind, result.duration.map(Formatting.duration)].compactMap(\.self).joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            Text(result.title)
                .scaledFont(15, weight: .semibold)
                .foregroundStyle(theme.text)
            Text(result.artist)
                .scaledFont(13)
                .foregroundStyle(theme.textSecondary)
            Text(detail)
                .scaledFont(13)
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func search(_ query: Query) async {
        let (title, artist) = (
            query.title.trimmingCharacters(in: .whitespacesAndNewlines),
            query.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !title.isEmpty else {
            results = .success([])
            return
        }
        results = nil
        do {
            let found = try await LyricsSearch.results(title: title, artist: artist)
            guard !Task.isCancelled else { return }
            results = .success(found)
        } catch {
            // Unless closed or searched again
            if !Task.isCancelled { results = .failure(error) }
        }
    }
}

/// Keeps typing state apart so keystrokes never rebuild the results list
private struct LyricsSearchFields: View {
    let submit: (String, String) -> Void

    @State private var title: String
    @State private var artist: String

    init(initialTitle: String, initialArtist: String, submit: @escaping (String, String) -> Void) {
        self.submit = submit
        _title = State(initialValue: initialTitle)
        _artist = State(initialValue: initialArtist)
    }

    var body: some View {
        let empty = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(spacing: 8) {
            TextField("Title", text: $title)
                .settingField(autocapitalization: .words)
            TextField("Artist", text: $artist)
                .settingField(autocapitalization: .words)
            PillButton(title: "Search", primary: true) { submit(title, artist) }
                .disabled(empty)
        }
        .onSubmit { if !empty { submit(title, artist) } }
        .padding(Metrics.pagePadding)
    }
}
