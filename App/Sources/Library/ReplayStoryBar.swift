import SwiftUI

/// The story's pages as segments, the one showing filled as its time passes
struct ReplayStoryBar: View {
    let count: Int
    let page: Int
    /// When the page last ran on, nil while it waits
    let since: Date?
    /// Its time before that
    let shown: TimeInterval

    @Environment(\.theme) private var theme

    var body: some View {
        // Pulled by the timeline while running, so nothing above redraws as it fills
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: since == nil)) { timeline in
            let current = (shown + (since.map { timeline.date.timeIntervalSince($0) } ?? 0)) / ReplayStory.pageTime
            HStack(spacing: 4) {
                ForEach(0..<count, id: \.self) { index in
                    Capsule()
                        .fill(theme.ink.opacity(0.3))
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(theme.text)
                                // Scaled rather than resized, so a filling bar never lays out
                                .scaleEffect(x: index < page ? 1 : index == page ? min(max(current, 0), 1) : 0, anchor: .leading)
                        }
                        .clipShape(Capsule())
                }
            }
            .frame(height: 3)
        }
        .frame(maxWidth: .infinity, minHeight: 40)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Replay")
        .accessibilityValue("Page \(page + 1) of \(count)")
    }
}
