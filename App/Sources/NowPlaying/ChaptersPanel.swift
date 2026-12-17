import SwiftUI
import YTMCore

/// An episode's chapters in place of lyrics, loading them itself as the phone's scrubber is off page meanwhile
struct ChaptersPanel: View {
    /// For a pull down past the top of the list
    let close: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var playing: Int?
    @State private var seekHold = SeekHold()
    @State private var position = ScrollPosition(idType: Int.self)

    var body: some View {
        let player = app.player
        Group {
            switch player.markers?.chapters {
            case nil where player.markersError == nil:
                // Rows of a chapter's height
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<8, id: \.self) { Bone(width: Bone.length($0), height: 16).frame(height: Theme.queueRow) }
                }
                .padding(.horizontal, NowPlayingScreen.padding)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .skeleton()
            case let chapters? where !chapters.isEmpty:
                list(chapters)
            default:
                // None, or failed and offered again
                let error = player.markersError
                VStack(alignment: .leading, spacing: 16) {
                    (error.map(Text.init(verbatim:)) ?? Text("No chapters"))
                        .scaledFont(15)
                        .foregroundStyle(theme.textSecondary)
                    if error != nil {
                        PillButton(title: "Try again", small: true) { player.loadMarkers() }
                    }
                }
                .padding(NowPlayingScreen.padding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .loadsMarkers()
    }

    private func list(_ chapters: [Chapter]) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(chapters.indices, id: \.self) { index in
                    row(chapters[index], at: index)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, NowPlayingScreen.padding - 8)
            .padding(.vertical, 8)
        }
        .scrollPosition($position, anchor: .center)
        .onScrollPhaseChange { old, new, context in
            if pulledPastTop(old, new, context.geometry) { close() }
        }
        .mask(SidePanel.fade)
        .background {
            MarkerClock(rows: .chapters(chapters), seekHold: seekHold) { index in
                guard playing != index else { return }
                // Brought into view once, then left to the user
                if playing == nil, let index { position.scrollTo(id: index, anchor: .center) }
                playing = index
            }
        }
    }

    private func row(_ chapter: Chapter, at index: Int) -> some View {
        let playing = index == self.playing
        return Button {
            app.player.seek(to: chapter.start)
            // At once, as the clock may lag a seek
            self.playing = index
        } label: {
            HStack(spacing: 12) {
                Text(chapter.title)
                    .scaledFont(14, weight: playing ? .bold : .medium)
                    .foregroundStyle(theme.text)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(Formatting.duration(Int(chapter.start)))
                    .monospacedDigit()
                    .scaledFont(13)
                    .foregroundStyle(theme.textSecondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: Theme.queueRow)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .accessibilityAddTraits(playing ? .isSelected : [])
    }
}
