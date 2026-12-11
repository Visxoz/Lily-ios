import SwiftUI
import YTMCore

/// Lyrics found by names typed in, for songs the sites file under other names
struct LyricsSearchSheet: View {
    let pick: (LyricsSearch.Result) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var title: String
    @State private var artist: String
    /// Bumped by each search and Try again
    @State private var searches = 0
    @State private var results: Result<[LyricsSearch.Result], any Error>?

    /// Starts from `song`'s names as the sites file them
    init(song: Track, pick: @escaping (LyricsSearch.Result) -> Void) {
        self.pick = pick
        let names = LyricsSearch.names(of: song)
        _title = State(initialValue: names.title)
        _artist = State(initialValue: names.artist)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                fields
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .sheetChrome("Search for lyrics", dismiss: dismiss, theme: theme)
        }
        // Cancelled by the next search or by closing, so only the latest answer lands
        .task(id: searches) { await search() }
    }

    private var fields: some View {
        VStack(spacing: 8) {
            TextField("Title", text: $title)
                .settingField(autocapitalization: .words)
            TextField("Artist", text: $artist)
                .settingField(autocapitalization: .words)
            PillButton(title: "Search", primary: true) { searches += 1 }
                .disabled(trimmed(title).isEmpty)
        }
        .onSubmit { if !trimmed(title).isEmpty { searches += 1 } }
        .padding(Metrics.pagePadding)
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
            VStack(spacing: 20) {
                Text(sentence(for: error))
                    .scaledFont(15)
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
                PillButton(title: "Try again", primary: true) { searches += 1 }
            }
            .padding(24)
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

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func search() async {
        let (title, artist) = (trimmed(self.title), trimmed(self.artist))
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
