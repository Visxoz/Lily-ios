import SwiftUI
import YTMCore

/// Fixed size and type, so neither screen nor Dynamic Type changes what is sent
struct LyricCard: View {
    /// Four by five, which Messages and Photos show whole, exported 1080 by 1350
    static let size = CGSize(width: 360, height: 450)
    static let exportScale: CGFloat = 3
    /// Black's, whatever the app's look, as the mesh is made for white text
    private static let theme = Theme(look: .black, accent: Theme.lily)

    let shared: LyricShare
    let run: ClosedRange<Int>

    var body: some View {
        let theme = Self.theme
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                if let artwork = shared.artwork {
                    Image(decorative: artwork, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(shared.track.title)
                        .scaledFont(15, weight: .bold)
                        .foregroundStyle(theme.text)
                    Text(shared.track.artistNames)
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(theme.textSecondary)
                }
                .lineLimit(1)
            }
            // Smaller type only where five long lines won't fit
            ViewThatFits(in: .vertical) {
                lines(size: 26)
                lines(size: 22)
                lines(size: 19)
                lines(size: 16).minimumScaleFactor(0.5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            Text(verbatim: "Lily")
                .scaledFont(13, weight: .bold)
                .foregroundStyle(theme.textSecondary)
        }
        .padding(28)
        .frame(width: Self.size.width, height: Self.size.height)
        .background {
            if let mesh = shared.mesh { ArtworkMesh(mesh: mesh) } else { theme.panel }
        }
        .environment(\.theme, theme)
        // Bold Text too, unseen by the renderer, so preview and export match
        .dynamicTypeSize(.large)
        .environment(\.legibilityWeight, .regular)
    }

    private func lines(size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: size / 2) {
            ForEach(run, id: \.self) { index in
                Text(shared.lines[index])
            }
        }
        .scaledFont(size, weight: .bold)
        .foregroundStyle(Self.theme.text)
    }
}
