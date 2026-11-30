import SwiftUI
import YTMCore

/// What a lyric card is made of, taken as it opens, so a song changing underneath leaves it be
struct LyricShare: Identifiable {
    let track: Track
    /// The sung lines without breaks, never empty
    let lines: [String]
    /// The line playing as it opened, else the first
    let start: Int
    /// Already in memory, as `ImageRenderer` draws only what it has
    let artwork: CGImage?
    let mesh: [RGB]?

    var id: String { track.id }
}

extension AppModel {
    /// Over Now Playing once the card's small artwork is in hand, starting at `current`, the line the lyrics show lit
    func shareLyrics(_ lyrics: Lyrics, from current: Int?) async {
        // Breaks left out, so none is picked alone or counts towards the five
        let lines = lyrics.lines.filter { !Lyrics.isBreak($0) }
        guard let track = player.current, !lines.isEmpty else { return }
        // In a break, the line sung next
        let start = min(lyrics.lines.prefix(current ?? 0).count(where: { !Lyrics.isBreak($0) }), lines.count - 1)
        let mesh = artwork?.mesh
        var image = track.thumbnail.flatMap { ArtworkImage.cachedAnySize($0, preferring: ImagePipeline.smallEdge, scale: LyricCard.exportScale) }
        if image == nil, let url = track.thumbnail {
            image = await ImagePipeline.shared.image(for: url, pixelEdge: ImagePipeline.smallEdge)
        }
        guard sheet == .nowPlaying, player.current?.id == track.id else { return }
        lyricShare = LyricShare(track: track, lines: lines, start: start, artwork: image, mesh: mesh)
    }
}

/// Lines are picked as one run, so the card reads as sung
struct LyricShareSheet: View {
    let shared: LyricShare

    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var run: ClosedRange<Int>

    private static let maxLines = 5
    private static let previewScale: CGFloat = 0.6

    init(shared: LyricShare) {
        self.shared = shared
        _run = State(initialValue: shared.start...shared.start)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                LyricCard(shared: shared, run: run)
                    .scaleEffect(Self.previewScale, anchor: .topLeading)
                    .frame(
                        width: LyricCard.size.width * Self.previewScale, height: LyricCard.size.height * Self.previewScale,
                        alignment: .topLeading
                    )
                    .clipShape(RoundedRectangle(cornerRadius: Theme.panelRadius))
                HStack {
                    Text("Pick up to five lines")
                        .scaledFont(13)
                        .foregroundStyle(theme.textSecondary)
                    Spacer()
                    PillButton(title: "Share", primary: true, small: true, action: share)
                }
                .padding(.horizontal, 24)
                lines
            }
            .padding(.top, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.menu)
            .navigationTitle("Share lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .tint(theme.text)
                }
            }
        }
    }

    private var lines: some View {
        ScrollViewReader { scroller in
            ScrollView {
                // Not lazy, as the lyrics panel's isn't, so the first line picked is there to scroll to
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(shared.lines.indices, id: \.self) { index in
                        let picked = run.contains(index)
                        Button {
                            run = Self.picking(index, in: run)
                        } label: {
                            Text(shared.lines[index])
                                .scaledFont(16, weight: .semibold)
                                .foregroundStyle(picked ? theme.text : theme.textSecondary)
                                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: Theme.panelRadius).fill(picked ? theme.accent.opacity(0.18) : .clear))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPress())
                        .accessibilityAddTraits(picked ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 12)
            }
            .onAppear { scroller.scrollTo(shared.start, anchor: .center) }
        }
    }

    /// An end of a longer run lets go of it, so one line always stays, the line beside either end joins it, the far
    /// end letting go past `maxLines`, and any other line starts a new run
    private static func picking(_ index: Int, in run: ClosedRange<Int>) -> ClosedRange<Int> {
        if run.count > 1, index == run.lowerBound { return index + 1...run.upperBound }
        if run.count > 1, index == run.upperBound { return run.lowerBound...index - 1 }
        if index == run.lowerBound - 1 { return index...min(run.upperBound, index + maxLines - 1) }
        if index == run.upperBound + 1 { return max(run.lowerBound, index - maxLines + 1)...index }
        return index...index
    }

    /// Drawn afresh at the export's scale and handed to iOS's share sheet, Lily itself sending nothing
    private func share() {
        let renderer = ImageRenderer(content: LyricCard(shared: shared, run: run))
        renderer.scale = LyricCard.exportScale
        renderer.isOpaque = true
        guard let image = renderer.uiImage else { return }
        app.share(image, title: [shared.track.title, shared.track.artistNames].filter { !$0.isEmpty }.joined(separator: "  •  "))
    }
}
