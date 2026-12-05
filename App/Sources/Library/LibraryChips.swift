import SwiftUI
import YTMCore

/// Library's lists by name, a tap bringing one's header to the top
struct LibraryChips: View {
    let sections: [YTMCore.Section]
    /// Scrolls to the section at this index
    let jump: (Int) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lists = sections.indices.filter { LibraryList(sections[$0], on: .library) != nil }
        if lists.count > 1 {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(lists, id: \.self) { index in
                        Pill(title: "\(sections[index].title)", active: false) {
                            withAnimation(reduceMotion ? nil : .smooth) { jump(index) }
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
}
