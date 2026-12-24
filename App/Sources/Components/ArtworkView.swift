import SwiftUI
import YTMCore

struct ArtworkView: View {
    let url: String?
    let size: CGFloat
    var round = false
    var radius: CGFloat = 4
    /// For sharing a decode made elsewhere rather than one at the size drawn.
    var pixelEdge: Int?
    /// Cast by a shape behind the opaque artwork, so the blur comes from a path once instead of being rendered off
    /// screen each frame the image fades in or resizes.
    var shadow: (colour: Color, radius: CGFloat, y: CGFloat)?
    /// Shows only art already in memory, skipping disk and network fetches
    var cachedOnly = false

    @Environment(\.theme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: round ? size / 2 : radius)
        ArtworkImage(url: url, edge: size, pixelEdge: pixelEdge, cachedOnly: cachedOnly)
            .frame(width: size, height: size)
            .background(theme.highlight)
            .clipShape(shape)
            .background {
                if let shadow {
                    shape.fill(theme.highlight).shadow(color: shadow.colour, radius: shadow.radius, y: shadow.y)
                }
            }
    }
}

/// Small artwork shares one decode, `ImagePipeline.smallEdge`, so a song's rows and mini player reuse it. An image
/// already in memory shows on the first frame, so scrolling back never flickers.
struct ArtworkImage: View {
    let url: String?
    /// The shorter side drawn, in points: what the decode is sized to.
    let edge: CGFloat
    var placeholder = true
    var pixelEdge: Int?
    /// The width drawn in pixels, where a wide image fills a narrower frame (a banner), so no more of it is held.
    var pixelWidth: Int?
    var placeholderIcon: Icon = .note
    var placeholderScale: CGFloat = 0.38
    var placeholderColour: Color?
    /// Shows only art already in memory, skipping disk and network fetches
    var cachedOnly = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.isBackgrounded) private var isBackgrounded
    @Environment(\.offPage) private var offPage
    @Environment(\.scroller) private var scroller
    @Environment(\.theme) private var theme
    @State private var loaded: Loaded?

    private struct Key: Hashable {
        let url: String
        let pixels: Int
        let width: Int?
    }

    private struct LoadKey: Hashable {
        let key: Key?
        let cachedOnly: Bool

        func satisfied(by loaded: Loaded?) -> Bool {
            guard let loaded else { return key == nil }
            return loaded.key == key && (loaded.exact || cachedOnly)
        }
    }

    private struct Loaded {
        let key: Key
        let image: CGImage
        let exact: Bool
    }

    var body: some View {
        let width = resolvedWidth
        let key = url.map { Key(url: $0, pixels: pixels(width: width), width: width) }
        // Off-page and background views wait for visibility before fetching from disk or network
        let request = LoadKey(key: key, cachedOnly: cachedOnly)
        let deferred = key != nil && !request.satisfied(by: loaded) && (isBackgrounded || offPage)
        ZStack {
            if let key, let image = image(for: key) {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            } else if placeholder {
                IconView(icon: placeholderIcon, size: edge * placeholderScale, colour: placeholderColour ?? theme.textDim)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: deferred ? nil : request) {
            if !deferred { await load(request) }
        }
        // A lazy list can keep its rows' state once scrolled past, so a long one would hold every row's art beyond
        // the memory cache's budget; shown again, the cache's copy draws on the first frame.
        .onDisappear { loaded = nil }
    }

    private var resolvedWidth: Int? {
        guard let pixelWidth, pixelWidth > 0 else { return nil }
        return ImagePipeline.quantised(pixelWidth)
    }

    private func pixels(width: Int?) -> Int {
        if let pixelEdge {
            return width == nil ? pixelEdge : ImagePipeline.quantised(pixelEdge)
        }
        let raw = Int((edge * displayScale).rounded(.up))
        guard width != nil else { return ImagePipeline.canonicalEdge(for: raw) }
        return ImagePipeline.quantised(max(raw, ImagePipeline.smallEdge))
    }

    /// Until the load has run, a copy already in memory at any size stands in.
    private func image(for key: Key) -> CGImage? {
        if let loaded, loaded.key == key { return loaded.image }
        if let width = key.width, let image = ImagePipeline.shared.cachedImage(for: key.url, pixelEdge: key.pixels, maxWidth: width) {
            return image
        }
        return ImagePipeline.shared.cachedImage(for: key.url, atLeast: key.pixels, orSmaller: true)
    }

    private func load(_ request: LoadKey) async {
        guard !request.satisfied(by: loaded) else { return }
        guard let key = request.key else {
            loaded = nil
            return
        }
        if let image = ImagePipeline.shared.cachedImage(for: key.url, pixelEdge: key.pixels, maxWidth: key.width) {
            loaded = Loaded(key: key, image: image, exact: true)
            return
        }
        if request.cachedOnly {
            // Any size in memory, so opening a card's page or playing it never waits on a download
            if let image = ImagePipeline.shared.cachedImage(for: key.url, atLeast: key.pixels, orSmaller: true) {
                loaded = Loaded(key: key, image: image, exact: false)
            }
            return
        }
        if scroller?.dragging == true {
            // Rows the thumb flies past are gone before this is up
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
        }
        let start = ContinuousClock.now
        guard let image = await ImagePipeline.shared.image(for: key.url, pixelEdge: key.pixels, maxWidth: key.width), !Task.isCancelled else {
            return
        }
        let next = Loaded(key: key, image: image, exact: true)
        // A disk-cache hit lands within a frame or two; fading it in reads as a reload, so only a slow fetch fades.
        if ContinuousClock.now - start < .milliseconds(120) {
            loaded = next
        } else {
            withAnimation(.easeOut(duration: 0.3)) { loaded = next }
        }
    }
}

/// Collects and prefetches first-viewport artwork off the main actor, cards first then small thumbnails
nonisolated enum ArtworkPrefetch {
    struct Options: Sendable {
        var carousels: Int
        var includeTracks = false
        var gridLimit: Int?
        var gridIsSmall = false
    }

    @concurrent
    static func prefetch(_ sections: [YTMCore.Section], options: Options) async {
        var cards: [String] = []
        var small: [String] = []
        var sawSpeedDial = false
        var carousels = 0
        var sawGrid = false
        var sawTracks = false
        for section in sections {
            switch section {
            case .cards(let s):
                switch s.layout {
                case .speedDial where !sawSpeedDial:
                    sawSpeedDial = true
                    cards += s.cards.prefix(9).compactMap(\.thumbnail)
                case .carousel where carousels < options.carousels:
                    carousels += 1
                    cards += s.cards.prefix(4).compactMap(\.thumbnail)
                case .grid where !sawGrid:
                    guard let limit = options.gridLimit else { break }
                    sawGrid = true
                    let urls = s.cards.prefix(limit).compactMap(\.thumbnail)
                    if options.gridIsSmall { small += urls } else { cards += urls }
                default:
                    break
                }
            case .tracks(let s) where options.includeTracks && !sawTracks:
                sawTracks = true
                small += s.tracks.prefix(6).compactMap(\.thumbnail)
            default:
                break
            }
        }
        if !cards.isEmpty, !Task.isCancelled {
            await ImagePipeline.shared.prefetch(cards, pixelEdge: ImagePipeline.cardEdge)
        }
        if !small.isEmpty, !Task.isCancelled {
            await ImagePipeline.shared.prefetch(small, pixelEdge: ImagePipeline.smallEdge)
        }
    }
}
