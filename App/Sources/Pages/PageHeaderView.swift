import SwiftUI
import YTMCore

struct PageHeaderView: View {
    let header: PageHeader
    /// On the accent where the page has no artwork
    let icon: Icon?
    let canPlay: Bool
    let canShuffle: Bool
    let canRadio: Bool
    /// The artwork blurred, which a banner fades into towards its foot.
    let backdrop: PageBackdrop?
    /// The navigation bar's height, which a banner reaches up under.
    let topInset: CGFloat
    /// The banner's quantised width in pixels, which its decode is cut to, nil until measured
    let bannerPixelWidth: Int?
    /// The banner's quantised height in pixels, which the page's backdrop shares, nil until known
    let bannerPixels: Int?
    /// Under iPhone Duo's column of tabs only; elsewhere it would mirror the banner into the pull to refresh's space.
    let extendsBanner: Bool
    /// Wider than tall, as iPhone Duo open.
    let isWide: Bool
    let download: DownloadButton?
    /// The page's address, which a menu at the end of the buttons copies and shares.
    let link: String?
    /// The page from YouTube, which saves and subscribes; nil for one held on the device.
    let model: PageModel?
    /// A search's top artist, which the banner opens
    let topResult: Card?
    /// Opens the rename or delete dialog of the account's own playlist; nil for any other page.
    let edit: ((PlaylistDialog) -> Void)?
    let perform: (HeaderAction) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var fit = ActionsFit()

    private nonisolated static let actionsSpace = "actions"
    private static let frostFade = PageTint.fade(from: 0.2, to: 0.45, edge: .bottom)
    private static let washFade = PageTint.fade(from: 0.15, to: 0.45, edge: .bottom)
    private static let bottomFadeNarrow = PageTint.fade(from: 0.7)
    private static let bottomFadeWide = PageTint.fade(from: 0.8)
    private static let wideSideFade = PageTint.fade(from: 0.3, to: 0.6, edge: .leading)

    /// The page samples its tint at this size (and a banner's width) too, so the decode is shared.
    static func artEdge(_ header: PageHeader, topInset: CGFloat, wide: Bool) -> CGFloat {
        header.banner ? Metrics.bannerHeight + topInset : Metrics.headerArt(wide: wide)
    }

    /// Canonical banner decode height independent of top safe-area variations, so Search and Artist share one cached cover
    static func bannerPixelHeight(displayScale: CGFloat) -> Int {
        let raw = max(Int(((Metrics.bannerHeight + 120) * displayScale).rounded(.up)), ImagePipeline.smallEdge)
        return ImagePipeline.quantised(raw)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if header.banner {
                if let topResult {
                    // Shaped to its frame, so a touch on the bar above doesn't open it
                    Button { app.activate(topResult) } label: { banner.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .contextMenu { CardMenu(card: topResult) }
                } else {
                    banner
                }
            } else {
                VStack(spacing: 20) {
                    if hasArt, header.thumbnail == nil, let icon {
                        iconTile(icon)
                    } else if hasArt {
                        ArtworkView(
                            url: header.thumbnail, size: Self.artEdge(header, topInset: topInset, wide: isWide), radius: 10,
                            pixelEdge: ImagePipeline.playerEdge, shadow: (theme.shadowDeep, 28, 14)
                        )
                    }
                    HeaderText(header: header, foreground: theme.text, secondary: theme.textSecondary, centred: hasArt) {}
                        .frame(maxWidth: .infinity, alignment: hasArt ? .center : .leading)
                }
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.top, 16)
                .padding(.bottom, hasArt ? 4 : 24)
            }

            if let about = header.description?.trimmingCharacters(in: .whitespacesAndNewlines), !about.isEmpty {
                PageAbout(text: about, centred: !header.banner && hasArt)
                    .padding(.horizontal, Metrics.pagePadding)
                    .padding(.vertical, 8)
            }

            if canPlay || canRadio || link != nil || saveToggle != nil || canSubscribe {
                // The room the row has, which the row inside measures itself against.
                Color.clear
                    .overlay(alignment: .leading) { actions }
                    .coordinateSpace(.named(Self.actionsSpace))
                    .padding(.horizontal, Metrics.pagePadding)
                    .frame(height: Metrics.actionsHeight)
            }
        }
    }

    private func iconTile(_ icon: Icon) -> some View {
        let edge = Metrics.headerArt(wide: isWide)
        return RoundedRectangle(cornerRadius: 10)
            .fill(theme.accentGradient)
            .shadow(color: theme.shadowDeep, radius: 28, y: 14)
            .frame(width: edge, height: edge)
            .overlay { IconView(icon: icon, size: edge * 0.45, colour: theme.onColour) }
            .accessibilityHidden(true)
    }

    private var banner: some View {
        let height = Self.artEdge(header, topInset: topInset, wide: isWide)
        return ZStack(alignment: .bottomLeading) {
            // Not loaded before the width, so no uncut decode lands in the cache
            ArtworkImage(
                url: bannerPixelWidth == nil ? nil : header.thumbnail, edge: height, placeholder: false,
                pixelEdge: bannerPixels,
                pixelWidth: bannerPixelWidth
            )
                .frame(height: height)
                // Frosted behind the text, laid out as the photo so the two line up
                .overlay {
                    if let frosted = backdrop?.frosted {
                        FrostedGlass(frosted: frosted)
                            // The banner's size, so fades measure it, not the overhanging image
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .mask(Self.frostFade)
                            .modifier(WideSideMask(enabled: isWide, mask: Self.wideSideFade))
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.5), value: backdrop?.frosted == nil)
                // The page's colour behind the text, so bright or dark patches don't show through
                .overlay {
                    LinearGradient(colors: [theme.panel.opacity(0), theme.panel.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                        .mask(Self.washFade)
                        .modifier(WideSideMask(enabled: isWide, mask: Self.wideSideFade))
                }
                .clipped()
                // Fades into the backdrop, so the songs below meet no edge
                .mask(isWide ? Self.bottomFadeWide : Self.bottomFadeNarrow)
                .backgroundExtensionEffect(isEnabled: extendsBanner)
            // Subscribe beside the subscriber count, leaving the row below room for words
            HeaderText(header: header, foreground: theme.text, secondary: theme.textSecondary) {
                subscribe(small: true)
            }
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.bottom, 20)
        }
        .frame(height: height)
        .padding(.top, -topInset)
    }

    private var hasArt: Bool {
        header.thumbnail != nil || canPlay
    }

    private var canSave: Bool {
        model != nil && header.saved != nil && header.playlistId != nil && header.editable != true
    }

    /// To the account, or signed out to the phone
    private var saveToggle: (saved: Bool, toggle: () -> Void)? {
        guard let model else { return nil }
        if canSave { return (header.saved == true, { app.toggleInLibrary(subscribe: false, in: model) }) }
        guard !app.isSignedIn, let card = Card(pinning: model.route, header), card.savesLocally else { return nil }
        return (app.locals.library.isSaved(card), { app.toggleSavedLocally(card) })
    }

    private var canSubscribe: Bool {
        model != nil && header.subscribed != nil && header.channelId != nil
    }

    /// Built once, so its download button and menu aren't made again for each width tried. Shuffle, then Play, drop
    /// their words where the row would overflow, then the icons narrow, as on iPhone Duo's outer screen.
    private var actions: some View {
        let narrow = fit.narrow
        return HStack(spacing: 0) {
            // The rest to the far end, unless they are all there is.
            if canPlay || canShuffle {
                if narrow {
                    pills(labels: 0, gap: 0)
                } else {
                    // Offered the room the icons leave, so the first that fits is the first whole row that would.
                    ViewThatFits(in: .horizontal) {
                        pills(labels: 2, gap: 8)
                        pills(labels: 1, gap: 8)
                        pills(labels: 0, gap: 8)
                    }
                }
            }
            icons(target: narrow ? 36 : 44)
        }
        .onGeometryChange(for: ActionsMeasure.self) { proxy in
            ActionsMeasure(width: proxy.size.width, room: proxy.bounds(of: .named(Self.actionsSpace))?.width ?? proxy.size.width)
        } action: { measure in
            // Only a full size row says whether the icons fit, and one that fits changes nothing, so pages opened don't redraw the header
            // Narrowed icons stay so after the row shortens until the room changes, measure the full size row apart if that shows
            if fit.narrow {
                fit.room = measure.room
            } else if measure.width > measure.room + 0.5 {
                fit = ActionsFit(room: measure.room, needed: measure.width)
            }
        }
    }

    /// `labels` is how many of Play and Shuffle keep their words; `gap` the least room before the icons.
    private func pills(labels: Int, gap: CGFloat) -> some View {
        HStack(spacing: 0) {
            if canPlay {
                ActionPill(icon: .play, title: "Play", primary: true, compact: labels < 1) { perform(.play) }
                    .padding(.trailing, 8)
            }
            if canShuffle {
                ActionPill(icon: .shuffle, title: "Shuffle", compact: labels < 2) { perform(.shuffle) }
            }
            Spacer(minLength: gap)
        }
    }

    /// `target` is the width of each icon's.
    private func icons(target: CGFloat) -> some View {
        HStack(spacing: 0) {
            if canRadio {
                IconButton(icon: .radio, size: target, iconSize: 24) { perform(.radio) }
                    .accessibilityLabel("Start radio")
            }
            download
            if let save = saveToggle {
                IconButton(icon: save.saved ? .inLibrary : .saveToPlaylist, size: target, iconSize: 24, active: save.saved, action: save.toggle)
                    .accessibilityLabel(save.saved ? "Remove from library" : "Save to library")
            }
            if !header.banner {
                subscribe(small: false).padding(.horizontal, 4)
            }
            if let link {
                Menu {
                    if let card = topResult ?? model.flatMap({ Card(pinning: $0.route, header) }) {
                        PinItem(card: card)
                        FolderItem(card: card)
                        if let artist = card.artist { BlockItem(artist: artist) }
                    }
                    LinkItems(link: link, title: header.title)
                    if case .playlist(let id)? = model?.route {
                        PlaylistExportItems(title: header.title) { [api = app.api] in try await api.wholePlaylistTracks(id) }
                    }
                    if let edit {
                        Button("Edit") { edit(.edit) }
                        Button("Remove duplicates") {
                            if let model, let count = app.duplicateCount(in: model) { edit(.duplicates(count)) }
                        }
                        Divider()
                        Picker("Who can see it", selection: privacy) {
                            ForEach(PlaylistPrivacy.allCases, id: \.self) { Text(plain: $0.title).tag($0) }
                        }
                        .pickerStyle(.inline)
                        if case .playlist(let id)? = model?.route, !app.libraryEdits.contains(id) {
                            Divider()
                            Button("Delete playlist", role: .destructive) { edit(.delete) }
                        }
                    }
                    if let model, app.isSignedIn, let entity = model.route.uploadEntity, !app.libraryEdits.contains(entity) {
                        Divider()
                        Button("Delete from uploads", role: .destructive) { model.deletingUpload = .album }
                    }
                } label: {
                    IconView(icon: .more, size: 24, colour: theme.textSecondary)
                        .frame(width: target, height: 44)
                        .contentShape(Circle())
                }
                .accessibilityLabel("More options")
            }
        }
    }

    @ViewBuilder private func subscribe(small: Bool) -> some View {
        if canSubscribe, let model {
            let subscribed = header.subscribed == true
            PillButton(title: subscribed ? "Subscribed" : "Subscribe", primary: !subscribed, small: small) {
                app.toggleInLibrary(subscribe: true, in: model)
            }
        }
    }

    /// Unknown shows as Private, as YouTube makes playlists.
    private var privacy: Binding<PlaylistPrivacy> {
        Binding(get: { header.privacy ?? .private }, set: { privacy in
            if let model { app.setPrivacy(privacy, in: model) }
        })
    }
}

/// On a wide screen the banner's frost and wash stay behind the text, skipped on portrait to avoid two offscreen masks
private struct WideSideMask: ViewModifier {
    let enabled: Bool
    let mask: LinearGradient

    func body(content: Content) -> some View {
        if enabled {
            content.mask(mask)
        } else {
            content
        }
    }
}

/// The action row's width and the room it has, measured together so neither is stale against the other.
private nonisolated struct ActionsMeasure: Equatable {
    let width: CGFloat
    let room: CGFloat
}

/// The icons narrow once a row with full-size ones overflows, and widen again once the room reaches that row.
private nonisolated struct ActionsFit: Equatable {
    var room: CGFloat = 0
    /// The row with full-size icons, when it overflowed; zero while it fits.
    var needed: CGFloat = 0

    var narrow: Bool { needed > room + 0.5 }
}

private struct HeaderText<Trailing: View>: View {
    let header: PageHeader
    let foreground: Color
    let secondary: Color
    /// Under centred artwork.
    var centred = false
    /// After the details, on their line.
    @ViewBuilder let trailing: Trailing

    var body: some View {
        VStack(alignment: centred ? .center : .leading, spacing: 4) {
            if !header.label.isEmpty {
                Text(header.label)
                    .headerLabel(secondary)
            }
            Text(header.title)
                .pageTitle(titleSize)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            // Left out when empty, or the stack would space around nothing.
            if !header.subtitle.isEmpty || !header.meta.isEmpty || Trailing.self != EmptyView.self {
                HStack(spacing: 12) {
                    details
                        .scaledFont(14)
                        .lineLimit(2)
                    trailing
                }
                .padding(.top, 2)
            }
        }
        .multilineTextAlignment(centred ? .center : .leading)
        .foregroundStyle(foreground)
    }

    @ViewBuilder private var details: some View {
        let subtitle = Text(header.subtitle).fontWeight(.bold)
        let meta = Text(header.meta).foregroundStyle(secondary)
        switch (header.subtitle.isEmpty, header.meta.isEmpty) {
        case (false, false): Text(joining: [subtitle, Text(verbatim: "  •  "), meta])
        case (false, true): subtitle
        case (true, false): meta
        case (true, true): EmptyView()
        }
    }

    private var titleSize: CGFloat {
        switch header.title.count {
        case ...12: 48
        case ...18: 40
        case ...28: 34
        default: 28
        }
    }
}
