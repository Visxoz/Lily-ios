import SwiftUI
import YTMCore

struct TopResultCard: View {
    let card: Card

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.fromSearch) private var fromSearch
    @State private var backdrop: PageBackdrop?

    var body: some View {
        let edge = Metrics.topResultEdge
        let shape = RoundedRectangle(cornerRadius: 14)
        Button { start(app.activate) } label: {
            HStack(spacing: 0) {
                // A cover runs to the card's edge; an artist's face stays whole in a circle
                ArtworkView(
                    url: card.thumbnail, size: card.kind == .artist ? edge - 24 : edge, round: card.kind == .artist, radius: 0,
                    pixelEdge: ImagePipeline.cardEdge
                )
                .frame(width: edge, height: edge)
                VStack(alignment: .leading, spacing: 0) {
                    Text(card.title)
                        .scaledFont(19, weight: .bold)
                        .foregroundStyle(theme.text)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text(card.subtitle)
                        .scaledFont(14)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        // Clear of the play button
                        .padding(.trailing, 50)
                }
                .padding(EdgeInsets(top: 14, leading: 16, bottom: 18, trailing: 14))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .frame(minHeight: edge)
            // The artwork frosted behind, as an artist's banner is, over the card colour until it's ready
            .background {
                theme.elevated.overlay {
                    if let frosted = backdrop?.frosted {
                        FrostedGlass(frosted: frosted).transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.4), value: backdrop?.frosted == nil)
            }
            .clipShape(shape)
            .contentShape(shape)
        }
        .buttonStyle(PressScale(scale: 0.98))
        .overlay(alignment: .bottomTrailing) {
            PlayButton(size: 46, glass: true) { start(app.play) }
                .padding(12)
        }
        .contextMenu { CardMenu(card: card) }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.top, 12)
        .task(id: card.thumbnail) {
            guard let url = card.thumbnail else {
                backdrop = nil
                return
            }
            let found = await ArtworkColours.backdrop(url: url, pixelEdge: ImagePipeline.cardEdge)
            if !Task.isCancelled { backdrop = found }
        }
    }

    /// A song started here joins the ones Search's landing lists
    private func start(_ action: (Card) -> Void) {
        if fromSearch, let track = card.track { app.history.recordSearchPlay(track) }
        action(card)
    }
}
