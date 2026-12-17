import SwiftUI
import YTMCore

/// Songs, playlists and artists like the one playing, asked for once per song and only while on screen
struct RelatedPanel: View, Equatable {
    let isShown: Bool
    /// For a pull down past the top of the list
    let close: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.offPage) private var offPage
    @State private var loaded: (id: String, sections: [YTMCore.Section])?
    /// Stops asking until Try again or the next show, so a failure isn't retried on every redraw
    @State private var failedId: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isShown == rhs.isShown
    }

    var body: some View {
        // Only songs YouTube makes a radio from have a Related tab
        let id = app.player.current.flatMap { $0.seedsRadio ? $0.id : nil }
        let failed = id != nil && failedId == id
        // The panel can stay open through a whole queue while the phone's locked
        let ask = isShown && !offPage && !failed ? id : nil
        Group {
            if let id, let loaded, loaded.id == id, !loaded.sections.isEmpty {
                list(loaded.sections, id: id)
            } else if id != nil, loaded?.id != id, !failed {
                // An unseen skeleton would pulse forever, draining battery
                if isShown, !offPage {
                    VStack(alignment: .leading, spacing: 0) {
                        SectionBones(layouts: [nil])
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .skeleton()
                } else {
                    Color.clear
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    (failed ? Text("Couldn't load related music") : Text("Nothing related"))
                        .scaledFont(15)
                        .foregroundStyle(theme.textSecondary)
                    if failed {
                        PillButton(title: "Try again", small: true) { failedId = nil }
                    }
                }
                .padding(NowPlayingScreen.padding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .task(id: ask) { await load(ask) }
        .onChange(of: isShown) { if !$1 { failedId = nil } }
    }

    private func list(_ sections: [YTMCore.Section], id: String) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections.indices, id: \.self) { SectionRows(section: sections[$0], width: 0) }
            }
            .padding(.vertical, 8)
        }
        .id(id)
        .onScrollPhaseChange { old, new, context in
            if pulledPastTop(old, new, context.geometry) { close() }
        }
        .mask(SidePanel.fade)
    }

    private func load(_ id: String?) async {
        guard let id, loaded?.id != id else { return }
        // Let rapid skips settle before asking YouTube for related shelves
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        do {
            let sections = try await app.api.related(videoId: id)
            // A late answer for a song since skipped is dropped
            guard !Task.isCancelled else { return }
            loaded = (id, sections)
        } catch {
            if !Task.isCancelled { failedId = id }
        }
    }
}
