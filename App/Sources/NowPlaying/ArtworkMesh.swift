import SwiftUI
import YTMCore

/// The artwork's colours in place, like a blurred copy without the cost
struct ArtworkMesh: View {
    private static let edge = ArtworkPalette.meshEdge
    private static let points = (0..<edge * edge).map { cell in
        SIMD2(Float(cell % edge), Float(cell / edge)) / Float(edge - 1)
    }

    /// `ArtworkColours.mesh`
    let mesh: [RGB]

    @Environment(\.theme) private var theme

    var body: some View {
        // Each row darker than the one above, the bottom by a third
        let colours = mesh.enumerated().map { cell, colour in
            theme.tint(colour.darker(Double(cell / Self.edge) / Double(2 * (Self.edge - 1))))
        }
        MeshGradient(width: Self.edge, height: Self.edge, points: Self.points, colors: colours)
    }
}
