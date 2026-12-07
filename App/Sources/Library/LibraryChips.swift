import SwiftUI
import YTMCore

/// Liked music's page, then Library's lists by name, a tap bringing one's header to the top
struct LibraryChips: View {
    let sections: [YTMCore.Section]
    let jump: (Int) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lists = sections.indices.filter { LibraryList(sections[$0], on: .library) != nil }
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                // Opens its page, as Library's playlists leave it out
                Pill(title: "Liked music", active: false) { app.open(.likedSongs) }
                // A lone list is already in view
                if lists.count > 1 {
                    ForEach(lists, id: \.self) { index in
                        Pill(title: "\(sections[index].title)", active: false) {
                            withAnimation(reduceMotion ? nil : .smooth) { jump(index) }
                        }
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, Metrics.pagePadding, for: .scrollContent)
        .scrollClipDisabled()
        .padding(.top, 8)
    }
}
