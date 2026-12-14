import SwiftUI
import YTMCore

/// Progress bar, masthead, mute, pause and close across the story's top
struct ReplayStoryTopBar: View {
    let count: Int
    let page: Int
    let slide: ReplayStorySlide
    let year: Int
    let palette: StorySlidePalette
    let go: (_ index: Int, _ haptic: Bool) -> Void
    let start: () -> Void
    /// The story's own dismiss, as the Duo's split pane may hand children another
    let close: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(StorySessionState.self) private var session
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Namespace private var glass

    /// The finale's bar shows full and the cover's empty, as neither runs a timer
    private var barShown: TimeInterval {
        switch slide {
        case .finale: StoryMotion.pageDuration
        case .cover: 0
        default: session.shown
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ReplayStoryBar(
                count: count,
                page: page,
                shown: barShown,
                since: session.since,
                running: session.ticking,
                runToken: session.runToken,
                duration: StoryMotion.pageDuration,
                ink: palette.text
            )
            .accessibilityAdjustableAction { adjustment in
                switch adjustment {
                case .increment: if slide == .cover { start() } else { go(page + 1, true) }
                case .decrement: go(page - 1, true)
                @unknown default: break
                }
            }
            HStack(spacing: 6) {
                StoryMasthead(year: year, showSubtitle: slide != .cover, isLight: palette.isLightChrome)
                Spacer(minLength: 4)
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        if app.player.hasStorySoundtrack {
                            let audible = app.player.isStorySoundtrackAudible
                            StoryGlassCircle(
                                icon: audible ? .volume : .volumeOff,
                                accessibilityLabel: audible ? "Mute" : "Unmute",
                                iconSize: 19,
                                isLight: palette.isLightChrome,
                                feedback: .skip
                            ) {
                                app.player.toggleStorySoundtrackMute()
                            }
                            .glassEffectID("mute", in: glass)
                        }
                        if slide != .cover, slide != .finale, !voiceOver {
                            StoryGlassCircle(
                                icon: session.userPaused ? .play : .pause,
                                accessibilityLabel: session.userPaused ? "Play" : "Pause",
                                iconSize: 19,
                                isLight: palette.isLightChrome,
                                feedback: .skip
                            ) {
                                session.userPaused.toggle()
                            }
                            .glassEffectID("pause", in: glass)
                        }
                        StoryGlassCircle(
                            icon: .close,
                            accessibilityLabel: "Close",
                            iconSize: 20,
                            isLight: palette.isLightChrome,
                            feedback: nil,
                            action: close
                        )
                        .glassEffectID("close", in: glass)
                    }
                }
            }
            .padding(.top, -6)
        }
        .frame(maxWidth: Fold.isPad ? 580 : .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .opacity(session.chromeDimmed ? 0.25 : 1)
    }
}

/// Bottom controls for Start Replay on cover, Save and Share on insights, plus Chapters on the finale
struct ReplayStoryControls: View {
    /// A Save or Share in flight, run above the Duo split branch so folding mid-export never cancels it
    struct Export: Equatable {
        enum Action {
            case save
            case share
        }

        let action: Action
        let slide: ReplayStorySlide

        func run(
            story: ReplayYearStory,
            plan: [String: Int],
            paletteCache: StoryPaletteCache,
            fallbackAccent: RGB,
            app: AppModel
        ) async {
            switch action {
            case .save:
                await StoryShareEngine.saveToPhotos(
                    slide: slide, story: story, plan: plan, paletteCache: paletteCache, fallbackAccent: fallbackAccent, app: app
                )
            case .share:
                await StoryShareEngine.share(
                    slide: slide, story: story, plan: plan, paletteCache: paletteCache, fallbackAccent: fallbackAccent, app: app
                )
            }
        }
    }

    let slides: [ReplayStorySlide]
    let page: Int
    let palette: StorySlidePalette
    let go: (_ index: Int, _ haptic: Bool) -> Void
    /// Leaves the cover, firing its own haptic
    let start: () -> Void

    @Environment(StorySessionState.self) private var session

    var body: some View {
        if !slides.isEmpty {
            let safePage = min(max(page, 0), slides.count - 1)
            let slide = slides[safePage]
            Group {
                if slide == .cover {
                    StoryGlassPill(
                        icon: .play,
                        title: "Start Replay",
                        tint: palette.accent,
                        isLight: palette.isLightChrome,
                        feedback: nil,
                        prominent: true,
                        action: start
                    )
                } else if slide == .finale {
                    GlassEffectContainer(spacing: 10) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                exportPills(for: slide)
                                chaptersMenu
                            }
                            VStack(spacing: 10) {
                                HStack(spacing: 10) {
                                    exportPills(for: slide)
                                }
                                chaptersMenu
                            }
                        }
                    }
                    .disabled(session.exporting != nil)
                } else {
                    GlassEffectContainer(spacing: 12) {
                        HStack(spacing: 12) {
                            exportPills(for: slide)
                        }
                    }
                    .disabled(session.exporting != nil)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .opacity(session.chromeDimmed ? 0.25 : 1)
        }
    }

    @ViewBuilder
    private func exportPills(for slide: ReplayStorySlide) -> some View {
        StoryGlassPill(
            icon: .download,
            title: "Save",
            busy: session.exporting == Export(action: .save, slide: slide),
            isLight: palette.isLightChrome
        ) {
            export(.save, slide: slide)
        }
        StoryGlassPill(
            icon: .share,
            title: "Share",
            busy: session.exporting == Export(action: .share, slide: slide),
            isLight: palette.isLightChrome
        ) {
            export(.share, slide: slide)
        }
    }

    private var chaptersMenu: some View {
        Menu {
            ForEach(slides.indices, id: \.self) { index in
                Button {
                    go(index, true)
                    AccessibilityNotification.ScreenChanged(nil).post()
                } label: {
                    Text(plain: slides[index].menuTitle)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text("Chapters")
                    .scaledFont(14, weight: .semibold)
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                IconView(icon: .chevron, size: 14, colour: palette.text)
                    .rotationEffect(.degrees(90))
            }
            .storyGlassCapsule()
        }
        .buttonStyle(.plain)
    }

    private func export(_ action: Export.Action, slide: ReplayStorySlide) {
        guard session.exporting == nil else { return }
        // Pause auto-advance when sharing an insight so it stays put behind iOS's share sheet
        if action == .share, slide != .finale { session.userPaused = true }
        session.exporting = Export(action: action, slide: slide)
    }
}
