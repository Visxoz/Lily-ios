import SwiftUI
import YTMCore

/// A wash in the shape of something still loading.
struct Bone: View {
    var width: CGFloat?
    var height: CGFloat?
    var radius: CGFloat = 4

    @Environment(\.theme) private var theme

    var body: some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(theme.ink.opacity(0.1))
            .frame(width: width, height: height)
    }

    /// Ragged, so lines read as text.
    private static let lengths: [CGFloat] = [170, 120, 150, 100, 140, 180, 130]

    static func length(_ index: Int) -> CGFloat {
        lengths[index % lengths.count]
    }
}

extension View {
    /// Shown after 250 ms, so a quick load never flashes it, then pulsing.
    func skeleton() -> some View {
        modifier(SkeletonPulse())
    }
}

private struct SkeletonPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.offPage) private var offPage
    @Environment(\.isBackgrounded) private var isBackgrounded
    @State private var due = false

    func body(content: Content) -> some View {
        // Holds still during the 250 ms grace period, off-page and in the background
        let pulsing = due && !reduceMotion && !offPage && !isBackgrounded
        content
            .phaseAnimator(pulsing ? [1, 0.5] : [1]) { bones, opacity in
                // The pulse starts with the first layout, which would otherwise slide the bones in from the corner.
                bones.transaction { $0.animation = nil }.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.8)
            }
            .opacity(due ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                withAnimation(Theme.normal) { due = true }
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading")
    }
}

/// Shaped as the route's page builder lays it out, so the page lands in place.
struct PageSkeleton: View {
    private static let homeShelfLayouts = YTMusic.homeShelves.map(\.layout)

    let route: Route

    @Environment(AppModel.self) private var app
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var isWide = false
    /// Home listed chips before this showed; ones its page brings would pop in at full strength as this fades out.
    @State private var holdsChips = false

    var body: some View {
        ZStack {
            if #available(iOS 27.1, *), isSplit {
                // `PageContent`'s halves, the header where it puts it in its own, the tracks beside it
                ArrangementView {
                    VStack(alignment: .leading, spacing: 0) {
                        HeaderBones(art: true, wide: isWide)
                    }
                    .frame(maxHeight: .infinity, alignment: Fold.isPad ? .center : .bottom)
                } secondary: {
                    VStack(alignment: .leading, spacing: 0) {
                        tracks
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                    .clipped()
                }
                .arrangementViewStyle(.split)
                .skeleton()
            } else {
                column
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isWide = $0 }
    }

    /// Albums' and playlists', whose header has art, the real page puts beside its tracks.
    private var isSplit: Bool {
        switch route {
        case .album, .playlist, .podcast: Fold.isSplit(sizeClass, isWide: isWide)
        default: false
        }
    }

    @ViewBuilder private var tracks: some View {
        // Its space only.
        TrackColumns()
            .hidden()
            .padding(.horizontal, Metrics.pagePadding)
        TrackBones(count: 10, art: !isAlbum)
    }

    private var column: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                switch route {
                // An uploaded artist's page is a list of songs
                case .album, .playlist, .podcast, .history, .librarySongs, .libraryUploads, .localPlaylist,
                     .artist where route.isUpload:
                    HeaderBones(art: true, wide: isWide)
                    tracks
                case .artist:
                    BannerBones()
                    SectionBones(layouts: [nil])
                case .libraryPlaylists, .libraryAlbums, .libraryArtists, .libraryUploadedAlbums, .libraryUploadedArtists, .releaseRadar, .folder:
                    HeaderBones(art: false)
                    GridBones()
                case .libraryPodcasts:
                    HeaderBones(art: false)
                    SectionBones(layouts: [nil, .grid])
                case .browse, .newReleases:
                    // Grids: a discography, most often, or new releases.
                    HeaderBones(art: false, label: false)
                    GridBones()
                case .library:
                    // Room for the live chips laid over the bones
                    LibraryChips().hidden()
                    SectionBones(layouts: [.grid])
                case .downloads, .yourFiles, .replay:
                    SectionBones(layouts: [.grid])
                case .explore:
                    SectionBones(layouts: [.chipRows, .carousel])
                case .moodsAndGenres:
                    HeaderBones(art: false, label: false)
                    SectionBones(layouts: [.chips])
                case .search(_, nil), .search(_, .library?), .search(_, .uploads?):
                    SectionBones(layouts: [nil])
                case .search(_, .songs?), .search(_, .videos?), .search(_, .episodes?):
                    tracks
                case .search:
                    GridBones()
                case .genre:
                    HeaderBones(art: false)
                    SectionBones(layouts: [.carousel, .carousel])
                case .charts:
                    HeaderBones(art: false, label: false)
                    SectionBones(layouts: [.carousel, .carousel])
                case .home, .homeMood:
                    // Sized by the real one, so the page lands without a jump at any text size
                    Greeting().hidden().overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 8) {
                            Bone(width: 130, height: 10)
                            Bone(width: 220, height: 28)
                        }
                        .padding(.horizontal, Metrics.pagePadding)
                    }
                    // Room for the live pills laid over the bones, fixed 32 pt pill plus 16 pt vertical padding;
                    // pill bones before Home first lists them, as signed in it nearly always does.
                    if app.isSignedIn, app.showsHomeChips, holdsChips || route == .home {
                        HStack(spacing: 8) {
                            if !holdsChips {
                                ForEach([44, 84, 64, 72, 88], id: \.self) { Bone(width: $0, height: 32, radius: 16) }
                            }
                        }
                        .padding(.horizontal, Metrics.pagePadding)
                        .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48, alignment: .leading)
                        .clipped()
                    }
                    if route != .home {
                        // A mood's shelves are its own, mostly carousels
                        SectionBones(layouts: [.carousel, .carousel, .carousel])
                    } else if app.isSignedIn {
                        SectionBones(layouts: Self.homeShelfLayouts)
                    } else {
                        // The charts, as `publicHome` orders them: Trending, New releases, Top artists, genres.
                        SectionBones(layouts: [nil, .carousel])
                        SectionTitleBone()
                        CarouselBones(round: true)
                        SectionBones(layouts: [.chips])
                    }
                }
            }
        }
        .scrollDisabled(true)
        .skeleton()
        .overlay(alignment: .topLeading) {
            // Out of the skeleton so the pills stay tappable and steady while a mood loads, as on Windows
            if route.isHome, holdsChips {
                VStack(alignment: .leading, spacing: 0) {
                    Greeting().hidden()
                    HomeChips()
                }
            } else if route == .library {
                LibraryChips()
            }
        }
        .onAppear { holdsChips = !app.homeChips.isEmpty }
    }

    private var isAlbum: Bool {
        if case .album = route { true } else { false }
    }
}

/// Only a header with art has songs, so details and actions.
private struct HeaderBones: View {
    let art: Bool
    var label = true
    var wide = false

    var body: some View {
        VStack(spacing: 20) {
            if art {
                let edge = Metrics.headerArt(wide: wide)
                Bone(width: edge, height: edge, radius: 10)
            }
            HeaderTextBones(label: label, details: art, centred: art)
                .frame(maxWidth: .infinity, alignment: art ? .center : .leading)
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.top, 16)
        .padding(.bottom, art ? 4 : 24)
        if art {
            ActionBones()
        }
    }
}

/// Stops at the bar; the real banner reaches under it.
private struct BannerBones: View {
    var body: some View {
        Bone(height: Metrics.bannerHeight, radius: 0)
            .overlay(alignment: .bottomLeading) {
                HeaderTextBones(label: true, details: true)
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.bottom, 20)
            }
        ActionBones()
    }
}

/// `HeaderText`'s lines, at their heights; it leaves out an empty label or details.
private struct HeaderTextBones: View {
    let label: Bool
    let details: Bool
    var centred = false

    var body: some View {
        VStack(alignment: centred ? .center : .leading, spacing: 4) {
            if label {
                Bone(width: 60, height: 10)
                    .frame(height: 14)
            }
            Bone(width: 220, height: 44)
                .frame(height: 57)
            if details {
                Bone(width: 160, height: 12)
                    .frame(height: 17)
                    .padding(.top, 2)
            }
        }
    }
}

private struct ActionBones: View {
    var body: some View {
        HStack(spacing: 10) {
            Bone(width: 104, height: 48, radius: 24)
            Bone(width: 128, height: 48, radius: 24)
        }
        .padding(.horizontal, Metrics.pagePadding)
        .frame(height: Metrics.actionsHeight)
    }
}
