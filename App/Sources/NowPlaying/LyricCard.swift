import SwiftUI
import YTMCore

/// Fixed size and type, so neither screen nor Dynamic Type changes what is sent
struct LyricCard: View {
    /// Four by five, which Messages and Photos show whole, exported 1080 by 1350
    static let size = CGSize(width: 360, height: 450)
    static let exportScale: CGFloat = 3
    /// Black's, whatever the app's look, as the backgrounds are made for white text
    static let theme = Theme(look: .black, accent: Theme.lily)

    /// The video draws the still parts once and only the lines each frame
    enum Layer {
        case whole, still, lines
    }

    let shared: LyricShare
    let style: LyricStyle
    let shape: LyricShape
    let showsName: Bool
    /// Song seconds, words lit as sung and the rest dim, nil lights every line
    var time: Double?
    var layer = Layer.whole

    var body: some View {
        let theme = Self.theme
        let still = layer != .lines
        VStack(alignment: .leading, spacing: 20) {
            if showsName {
                Text(verbatim: "Lily")
                    .scaledFont(13, weight: .bold)
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(still ? 1 : 0)
            }
            // Smaller type only where long lines won't fit, laid out the same in every frame as only the fill changes
            ViewThatFits(in: .vertical) {
                if shape == .story { lines(size: 30) }
                lines(size: 26)
                lines(size: 22)
                lines(size: 19)
                lines(size: 16).minimumScaleFactor(0.5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .opacity(layer == .still ? 0 : 1)
            footer
                .opacity(still ? 1 : 0)
        }
        .shareCard(size: shape.size) {
            if still { background }
        }
    }

    /// Small, as a card draws it, reusing memory or disk cache at any tier before touching the wire
    static func artwork(_ url: String?) async -> CGImage? {
        guard let url else { return nil }
        if let image = ArtworkImage.cachedAnySize(url, preferring: ImagePipeline.smallEdge) { return image }
        return await ImagePipeline.shared.image(for: url, pixelEdge: ImagePipeline.smallEdge)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let artwork = shared.artwork {
                Image(decorative: artwork, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(shared.track.title)
                    .scaledFont(15, weight: .bold)
                    .foregroundStyle(Self.theme.text)
                Text(shared.track.artistNames)
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(Self.theme.textSecondary)
            }
            .lineLimit(1)
        }
    }

    private var background: some View { Self.background(style, look: shared.look) }

    /// The card's and the sheet's style swatches, in the card's own look whatever the app's
    static func background(_ style: LyricStyle, look: LyricShare.Look?) -> some View {
        // Darker towards the foot, where the title sits
        let fade = LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
        return Group {
            if let look {
                if style == .solid {
                    Color(rgb: look.accent)
                } else if style == .frost, let frosted = look.frosted {
                    FrostedGlass(frosted: frosted).overlay(fade)
                } else {
                    ArtworkMesh(mesh: look.mesh).overlay(fade)
                }
            } else {
                theme.panel
            }
        }
        .environment(\.theme, theme)
    }

    private func lines(size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: size / 2) {
            // Sung words stay lit and the rest wait dim, so the card fills as the song goes
            ForEach(shared.lines.indices, id: \.self) { index in
                shared.lines[index].at(time ?? .infinity)
            }
        }
        .scaledFont(size, weight: .bold)
        .foregroundStyle(Self.theme.text)
    }
}

extension View {
    /// A shared card's size, look and type, the lyric card's and Replay's
    func shareCard(size: CGSize = LyricCard.size, @ViewBuilder background: () -> some View) -> some View {
        padding(28)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(background())
            .clipped()
            .environment(\.theme, LyricCard.theme)
            // Bold Text too, unseen by the renderer, so preview and export match
            .dynamicTypeSize(.large)
            .environment(\.legibilityWeight, .regular)
    }

    func shareCard(mesh: [RGB]?) -> some View {
        shareCard {
            if let mesh { ArtworkMesh(mesh: mesh) } else { LyricCard.theme.panel }
        }
    }

    /// A card shrunk to fit rather than laid out again, so it shows as sent
    func fitted(_ size: CGSize) -> some View {
        GeometryReader { proxy in
            clipShape(RoundedRectangle(cornerRadius: Theme.panelRadius))
                .scaleEffect(min(proxy.size.width / size.width, proxy.size.height / size.height, 1))
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}
