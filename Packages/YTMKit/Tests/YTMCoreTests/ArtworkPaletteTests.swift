import Foundation
import Testing
@testable import YTMCore

@Suite struct ArtworkPaletteTests {
    @Test func roundTripsHSL() {
        for colour in [RGB(r: 1, g: 0, b: 0), RGB(r: 0.2, g: 0.6, b: 0.4), RGB(r: 0.5, g: 0.5, b: 0.5), RGB(r: 0.1, g: 0.2, b: 0.9)] {
            let (h, s, l) = ArtworkPalette.hsl(colour)
            let back = ArtworkPalette.rgb(h, s, l)
            #expect(abs(back.r - colour.r) < 1e-9 && abs(back.g - colour.g) < 1e-9 && abs(back.b - colour.b) < 1e-9)
        }
    }

    @Test func turnsTheHueEitherWayPastRed() {
        let (red, magenta) = (RGB(r: 1, g: 0, b: 0), RGB(r: 1, g: 0, b: 1))
        #expect(ArtworkPalette.turned(red, by: -60) == magenta)
        #expect(ArtworkPalette.turned(magenta, by: 60) == red)
    }

    @Test func accentKeepsTheHueAndDarkens() throws {
        let accent = ArtworkPalette.accent(try image { _, _ in (230, 20, 20) })
        #expect(accent.r > accent.g && accent.r > accent.b)
        #expect(accent.r < 180.0 / 255, "dark enough for white text")
        let bright = try #require(ArtworkPalette.vivid(accent), "red artwork has a hue")
        #expect(bright.r > accent.r, "brighter")
        #expect(bright.r > bright.g && bright.r > bright.b, "same hue")
        #expect(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, _ in (128, 128, 128) })) == nil, "no hue to follow")
    }

    @Test func followsMutedAndMixedArtwork() throws {
        let blue = try #require(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, _ in (90, 100, 130) })), "a bluish photo has a hue")
        #expect(blue.b > blue.r && blue.b > blue.g)

        // Red and cyan halves, which average to grey.
        let halves = try #require(ArtworkPalette.vivid(ArtworkPalette.accent(try image { x, _ in x < 4 ? (230, 20, 20) : (20, 230, 230) })))
        let hue = ArtworkPalette.hsl(halves).h
        #expect(!(15..<165).contains(hue) && !(195..<345).contains(hue), "red or cyan")

        // A quarter of sky over beige buildings, the dull area the larger.
        let sky = try #require(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, y in y < 2 ? (90, 150, 220) : (200, 170, 130) })))
        #expect(sky.b > sky.r, "the sky, not the beige")

        #expect(ArtworkPalette.vivid(ArtworkPalette.accent(try image { _, _ in (40, 36, 32) })) == nil, "a cast isn't a colour")
        let yellow = ArtworkPalette.accent(try image { _, _ in (240, 220, 20) })
        #expect(ArtworkPalette.luminance(yellow) <= 0.18, "white text still reads on it")
    }

    @Test func makesAccentsReadableInEachLook() {
        let green = RGB(hex: 0x1db954)
        #expect(ArtworkPalette.luminance(ArtworkPalette.readable(green, look: .light)) <= 0.18, "darkened on white")
        let red = RGB(hex: 0xff0033)
        #expect(ArtworkPalette.readable(red, look: .dark) == red, "already fine on black")
        let blue = RGB(hex: 0x0000ff)
        #expect(ArtworkPalette.luminance(ArtworkPalette.readable(blue, look: .black)) >= 0.175, "lightened on black")
        let fixed = ArtworkPalette.readable(RGB(hex: 0xeeee22), look: .dark)
        #expect(ArtworkPalette.luminance(fixed) <= 0.3, "dark enough behind white icons")
        #expect(fixed.r > fixed.b, "keeps its hue")
    }

    @Test func meshKeepsColoursWhereTheySit() throws {
        let mesh = ArtworkPalette.colours(try image { _, y in y < 4 ? (230, 20, 20) : (255, 255, 255) }).mesh
        #expect(mesh.count == ArtworkPalette.meshEdge * ArtworkPalette.meshEdge)
        let (top, bottom) = (mesh[0], mesh[mesh.count - 1])
        #expect(top.r > top.g && top.r > top.b, "red at the top, where the artwork has it")
        #expect(abs(bottom.r - bottom.g) < 0.01 && abs(bottom.g - bottom.b) < 0.01, "white stays grey")
        #expect(mesh.allSatisfy { ArtworkPalette.luminance($0) <= 0.18 }, "white text reads across it")
    }

    @Test func readsAWideThumbnailAsShownCroppedToASquare() throws {
        // Blue in the middle, between black bars that a square crop leaves out.
        let (accent, mesh) = ArtworkPalette.colours(try image(16, 8) { x, _ in (4..<12).contains(x) ? (40, 80, 220) : (0, 0, 0) })
        #expect(accent.b > accent.r && accent.b > accent.g)
        #expect(mesh.allSatisfy { $0.b > $0.r + 0.05 }, "no cell takes the bars")
    }
}
