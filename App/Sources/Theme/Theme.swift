import SwiftUI
import YTMCore

/// Views take their colours from here, never literals.
nonisolated struct Theme: Equatable, Sendable {
    /// Lily's orchid, the accent when nothing else gives one.
    static let lily = RGB(hex: 0xd65db1)
    private static let jamColours = [
        0xf18ed3, 0xbca4ff, 0x58d8ba, 0xffa646, 0x8abfff, 0xf6979d, 0xbbd978, 0x72d4ed
    ].map(RGB.init(hex:))

    func jamColour(slot: UInt8) -> Color {
        let colour = Self.jamColours[Int(slot) % Self.jamColours.count]
        return Color(rgb: isLight ? colour.darker(0.85) : colour)
    }

    /// The icon's orchid-to-violet gradient, as its artwork runs it.
    static let lilyGradient = iconGradient(Color(rgb: RGB(hex: 0xf472d0)), Color(rgb: RGB(hex: 0x9b5cff)))

    /// Run as the icon's artwork runs it
    private static func iconGradient(_ from: Color, _ to: Color) -> LinearGradient {
        LinearGradient(
            stops: [.init(color: from, location: 0.2), .init(color: to, location: 0.8)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// The accent into `accentShade`, as Lily's icon runs orchid to violet
    var accentGradient: LinearGradient { Self.iconGradient(accent, accentShade) }

    /// Text into a soft touch of the accent, for Home's greeting
    var greetingGradient: LinearGradient {
        LinearGradient(
            stops: [.init(color: text, location: 0.4), .init(color: greetingAccent, location: 1)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    func accentBlend(_ weight: Double) -> RGB {
        accentRGB.mixed(with: accentShadeRGB, weight: weight)
    }

    static let panelRadius: CGFloat = 8
    /// Every queue row is this tall, so a dragged row's place is arithmetic.
    static let queueRow: CGFloat = 60
    static let fast = Animation.easeOut(duration: 0.12)
    static let normal = Animation.easeOut(duration: 0.22)

    /// Never System, which is resolved to the look it shows.
    let look: Look
    private let followsSystem: Bool
    /// The accent, already made readable in the look.
    let accent: Color
    /// The accent turned 50°, darker
    private let accentShade: Color
    private let accentRGB: RGB
    private let accentShadeRGB: RGB

    let panel: Color
    let elevated: Color
    let highlight: Color
    let menu: Color
    /// What translucent washes over the surfaces are made of.
    let ink: Color
    let hover: Color
    let divider: Color

    let text: Color
    let textSecondary: Color
    let textDim: Color
    /// Text on a fill of `text`'s colour, such as a primary button.
    let textInverse: Color
    let error: Color
    /// Text and icons on the accent, artwork and other strong colours: white in every look.
    let onColour = Color(rgb: .white)
    /// Under a speed dial title, dark in every look as the title is white
    static let titleShade = Color(rgb: .black).opacity(0.75)

    let shadowSoft = Color(rgb: .black).opacity(0.376)
    let shadow = Color(rgb: .black).opacity(0.5)
    let shadowDeep = Color(rgb: .black).opacity(0.565)

    /// Behind Home, a dark take on the accent, Lily's orchid gives #4d2140
    private let homeTint: RGB
    /// Precomputed end colour for `greetingGradient`, avoiding per-frame mixing
    private let greetingAccent: Color

    static func == (lhs: Theme, rhs: Theme) -> Bool {
        lhs.look == rhs.look && lhs.followsSystem == rhs.followsSystem && lhs.accentRGB == rhs.accentRGB
    }

    init(look: Look, accent: RGB, followsSystem: Bool = false) {
        let light = look == .light
        let black = look == .black
        func pick(_ lightHex: UInt32, _ blackHex: UInt32, _ darkHex: UInt32) -> Color {
            Color(rgb: RGB(hex: light ? lightHex : black ? blackHex : darkHex))
        }
        self.look = look
        self.followsSystem = followsSystem
        self.accent = Color(rgb: accent)
        accentRGB = accent
        // Capped, as blue turns to a cyan too bright for white
        accentShadeRGB = ArtworkPalette.readable(Self.shadedAccent(accent), look: .light)
        accentShade = Color(rgb: accentShadeRGB)
        panel = pick(0xffffff, 0x000000, 0x121212)
        elevated = pick(0xf0f0f0, 0x141414, 0x1f1f1f)
        highlight = pick(0xe0e0e0, 0x222222, 0x2a2a2a)
        menu = pick(0xffffff, 0x1a1a1a, 0x282828)
        ink = Color(rgb: light ? .black : .white)
        hover = ink.opacity(0.08)
        divider = ink.opacity(0.1)
        let textRGB = RGB(hex: light ? 0x0f0f0f : 0xffffff)
        text = Color(rgb: textRGB)
        textSecondary = Color(rgb: RGB(hex: light ? 0x5c5c5c : 0xb3b3b3))
        textDim = Color(rgb: RGB(hex: light ? 0x8a8a8a : 0x7a7a7a))
        textInverse = Color(rgb: light ? .white : .black)
        error = Color(rgb: RGB(hex: light ? 0xc4002b : 0xff6b81))
        homeTint = accent.mixed(with: .black, weight: 0.36)
        greetingAccent = Color(rgb: accent.mixed(with: textRGB, weight: 0.55))
    }

    /// Rotates hue by -50° and scales brightness by 0.88 without allocating `UIColor`
    private static func shadedAccent(_ rgb: RGB) -> RGB {
        let cMax = max(rgb.r, rgb.g, rgb.b)
        let cMin = min(rgb.r, rgb.g, rgb.b)
        let delta = cMax - cMin
        let saturation = cMax > 0 ? delta / cMax : 0
        var hue = 0.0
        if delta > 0 {
            if cMax == rgb.r {
                hue = ((rgb.g - rgb.b) / delta).truncatingRemainder(dividingBy: 6) / 6
                if hue < 0 { hue += 1 }
            } else if cMax == rgb.g {
                hue = ((rgb.b - rgb.r) / delta + 2) / 6
            } else {
                hue = ((rgb.r - rgb.g) / delta + 4) / 6
            }
        }
        let shifted = (hue + 1 - 50.0 / 360).truncatingRemainder(dividingBy: 1)
        let value = cMax * 0.88
        let sector = shifted * 6
        let index = Int(sector.rounded(.down)) % 6
        let frac = sector - sector.rounded(.down)
        let p = value * (1 - saturation)
        let q = value * (1 - saturation * frac)
        let t = value * (1 - saturation * (1 - frac))
        switch index {
        case 0: return RGB(r: value, g: t, b: p)
        case 1: return RGB(r: q, g: value, b: p)
        case 2: return RGB(r: p, g: value, b: t)
        case 3: return RGB(r: p, g: q, b: value)
        case 4: return RGB(r: t, g: p, b: value)
        default: return RGB(r: value, g: p, b: q)
        }
    }

    /// `artworkAccent` is the playing artwork's vivid colour, for the accent that follows it, `system` is the phone's
    /// appearance, for the System look
    init(look settingLook: Look, accent settingAccent: Accent, artworkAccent: RGB?, system: ColorScheme) {
        let followsSystem = settingLook == .system
        let look = followsSystem ? (system == .light ? .light : .black) : settingLook
        let accent = settingAccent.rgb.map(RGB.init(hex:)) ?? artworkAccent ?? Self.lily
        self.init(look: look, accent: ArtworkPalette.readable(accent, look: look), followsSystem: followsSystem)
    }

    init(settings: Settings, artworkAccent: RGB?, system: ColorScheme) {
        self.init(look: settings.look, accent: settings.accent, artworkAccent: artworkAccent, system: system)
    }

    var isLight: Bool { look == .light }
    /// For presentations that set their own scheme, such as the picker over Now Playing's dark clip.
    var colorScheme: ColorScheme { isLight ? .light : .dark }
    /// The window's scheme: nil under System, so the phone's own shows through.
    var preferredScheme: ColorScheme? { followsSystem ? nil : colorScheme }

    /// A colour picked for behind white text, such as an artwork's, paled in the light look so dark text reads on it.
    func tint(_ colour: RGB) -> Color {
        Color(rgb: isLight ? colour.mixed(with: .white, weight: 0.3) : colour)
    }

    func pageTint(_ colour: RGB?) -> Color {
        tint(colour ?? homeTint)
    }

    func discordStatus(_ status: DiscordStatus) -> Color {
        switch status {
        case .online: Color(rgb: RGB(hex: isLight ? 0x1a7f37 : 0x3ba55c))
        case .idle: Color(rgb: RGB(hex: isLight ? 0xb57600 : 0xfaa61a))
        case .dnd: Color(rgb: RGB(hex: isLight ? 0xc4002b : 0xed4245))
        }
    }

    /// The tint of a page without artwork, nil for Home, Explore, History, Downloads and Replay, whose tint follows the accent
    static func routeTint(_ route: Route) -> RGB? {
        switch route {
        case .home, .homeMood, .explore, .history, .downloads, .replay: nil
        case .library, .folder, .localPlaylist: RGB(hex: 0x3d1f5c)
        case .search: RGB(hex: 0x2a2a2a)
        default: RGB(hex: 0x333333)
        }
    }
}

extension EnvironmentValues {
    @Entry var theme = Theme(look: .black, accent: Theme.lily)
}

nonisolated extension RGB {
    static let white = RGB(r: 1, g: 1, b: 1)
    static let black = RGB(r: 0, g: 0, b: 0)

    /// `weight` of this colour, the rest of `other`.
    func mixed(with other: RGB, weight: Double) -> RGB {
        RGB(r: r * weight + other.r * (1 - weight), g: g * weight + other.g * (1 - weight), b: b * weight + other.b * (1 - weight))
    }

    /// The HSV value divided by 1 + `factor`, which scales every sRGB channel alike.
    func darker(_ factor: Double) -> RGB {
        RGB(r: r / (1 + factor), g: g / (1 + factor), b: b / (1 + factor))
    }
}

nonisolated extension Color {
    init(rgb: RGB) {
        self.init(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }
}
