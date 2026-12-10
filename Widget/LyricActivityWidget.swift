import ActivityKit
import SwiftUI
import WidgetKit

struct LyricActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LyricActivity.self) { context in
            SungLine(state: context.state, stale: context.isStale).padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    SungLine(state: context.state, stale: context.isStale)
                }
            } compactLeading: {
                Image(systemName: "music.note").accessibilityHidden(true)
            } compactTrailing: {
                Image(systemName: "quote.bubble").accessibilityHidden(true)
            } minimal: {
                Image(systemName: "music.note").accessibilityLabel("Lyrics")
            }
        }
    }
}

/// Stale once the app has missed a line, so a wrong one never stays up
private struct SungLine: View {
    let state: LyricActivity.ContentState
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(state.title).font(.subheadline.weight(.semibold))
                if !state.artist.isEmpty {
                    Text(state.artist).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            let line = stale ? nil : state.line
            Text(line ?? "♪")
                .font(.title3.weight(.bold))
                .lineLimit(2)
                .contentTransition(.opacity)
                .accessibilityHidden(line == nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
