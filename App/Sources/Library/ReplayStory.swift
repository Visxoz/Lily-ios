import SwiftUI
import UIKit
import YTMCore

/// Editorial year-in-review story played one slide at a time from a precomputed `ReplayYearStory`
struct ReplayStory: View {
    fileprivate enum StepDirection {
        case forward
        case backward
    }

    /// Only horizontal bounds matter for taps, so slide-up presentation fires no geometry churn
    private nonisolated struct HorizontalSpan: Equatable {
        let minX: CGFloat
        let width: CGFloat
    }

    /// Built once per open, so parent rebuilds never redo the artwork plan or palette cache
    struct Launch: Identifiable {
        let id = UUID()
        /// Frozen on open, as Replay updates in the background during live playback
        let story: ReplayYearStory
        let fallbackAccent: RGB
        let initialSlide: ReplayStorySlide
        let artworkTiers: [String: Int]
        let paletteCache = StoryPaletteCache()

        init(story: ReplayYearStory, fallbackAccent: RGB) {
            self.story = story
            self.fallbackAccent = fallbackAccent
            initialSlide = story.availableSlides.first ?? .finale
            artworkTiers = StoryArtworkPrefetcher.singleTierPlan(for: story)
            paletteCache.setActiveAnchor(StorySlidePalette.anchorArtworkURL(for: initialSlide, story: story))
        }
    }

    private let story: ReplayYearStory
    private let artworkTiers: [String: Int]
    private let paletteCache: StoryPaletteCache
    private let fallbackAccent: RGB
    @State private var session: StorySessionState

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase

    @State private var page = 0
    /// Held above the Duo split branch so folding or unfolding never replays slide entrances
    @State private var revealedPage: Int?
    @State private var isWide: Bool
    @State private var compactHeight = false
    @State private var gesture = GestureBox()

    init(launch: Launch) {
        let windowSize = UIApplication.shared.activeWindow?.bounds.size ?? .zero
        story = launch.story
        artworkTiers = launch.artworkTiers
        paletteCache = launch.paletteCache
        fallbackAccent = launch.fallbackAccent
        _session = State(initialValue: StorySessionState(initialSlide: launch.initialSlide))
        _isWide = State(initialValue: windowSize.width > windowSize.height)
    }

    var body: some View {
        let slides = story.availableSlides.isEmpty ? [.finale] : story.availableSlides
        let safePage = min(max(page, 0), slides.count - 1)
        let activeSlide = slides[safePage]
        let palette = paletteCache.palette(for: activeSlide, story: story, fallbackAccent: fallbackAccent)
        let chromeScheme: ColorScheme = palette.isLightChrome ? .light : .dark
        let isSplit = app.hasHinge && Fold.isSplit(sizeClass, isWide: isWide)
        let column = slideColumn(slides: slides, safePage: safePage, activeSlide: activeSlide, palette: palette, isSplit: isSplit)

        ZStack {
            StoryBackdrop(palette: palette, showTexture: activeSlide != .cover)
            // Not a Group, so folding iPhone Duo never restarts playback or prefetch tasks above
            ZStack {
                if #available(iOS 27.1, *), isSplit {
                    ArrangementView {
                        column
                    } secondary: {
                        StoryFoldEcho(url: Self.featuredArtwork(for: activeSlide, in: story), palette: palette)
                    }
                    .arrangementViewStyle(.split)
                } else {
                    column
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(DismissDrag(box: gesture))
        }
        // Kept above the split branch so folding Duo mid-export never cancels export or resets timers
        .background {
            StorySessionDriver(
                session: session, story: story, artworkTiers: artworkTiers, slides: slides, safePage: safePage,
                activeSlide: activeSlide, paletteCache: paletteCache, fallbackAccent: fallbackAccent
            ) { expectedPage in
                guard page == expectedPage else { return }
                go(to: expectedPage + 1, in: slides, haptic: false)
            }
            keyboardShortcuts(slides: slides, safePage: safePage, activeSlide: activeSlide)
        }
        .environment(session)
        .environment(\.theme, palette.theme)
        .environment(\.colorScheme, chromeScheme)
        .environment(\.storyArtworkTiers, artworkTiers)
        .environment(\.storySavingPower, app.player.savingPower)
        .environment(\.storyOnline, app.player.downloads.online != false)
        .environment(\.storyCompactHeight, compactHeight)
        // Presented from inside TabRoot, so reset `offPage` that `storyShown` sets on the tabs behind it
        .environment(\.offPage, false)
        .preferredColorScheme(chromeScheme)
        .cappedTypeSize()
        .accessibilityAction(.escape) { dismiss() }
        .accessibilityScrollAction { edge in
            if edge == .leading {
                go(to: safePage - 1, in: slides, haptic: true)
                AccessibilityNotification.ScreenChanged(nil).post()
            } else if edge == .trailing, activeSlide == .cover {
                startFromCover(slides: slides, safePage: safePage)
            } else if edge == .trailing {
                go(to: safePage + 1, in: slides, haptic: true)
                AccessibilityNotification.ScreenChanged(nil).post()
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { if app.hasHinge { isWide = $0 } }
        // Siri or an account switch moves the app on behind the cover
        .onChange(of: app.tab) { dismiss() }
        .onChange(of: app.accountGeneration) { dismiss() }
        .onAppear { app.storyShown = true }
        .onDisappear {
            app.storyShown = false
            app.storyRunning = false
            app.player.endStorySoundtrack()
            paletteCache.clear()
        }
    }

    private func slideColumn(
        slides: [ReplayStorySlide], safePage: Int, activeSlide: ReplayStorySlide, palette: StorySlidePalette, isSplit: Bool
    ) -> some View {
        let isCover = activeSlide == .cover
        let step = { (index: Int, haptic: Bool) in go(to: index, in: slides, haptic: haptic) }
        let start = { startFromCover(slides: slides, safePage: safePage) }
        let stageWidth: CGFloat = Fold.isPad && sizeClass == .regular ? 540 : 480
        let transition = StorySlideTransition(
            box: gesture, instant: reduceMotion || app.player.savingPower, isRTL: layoutDirection == .rightToLeft
        )
        let stage = ZStack {
            // Keep vertical safe-area bleed inside each slide identity so leaving Cover never snap-clips
            StorySlideHost(slide: activeSlide, story: story, palette: palette, alreadyRevealed: revealedPage == safePage) {
                revealedPage = safePage
            }
            .frame(maxWidth: isCover ? .infinity : stageWidth, maxHeight: .infinity)
            .padding(.horizontal, isCover ? 0 : 24)
            .padding(.top, isCover ? 0 : 72)
            .padding(.bottom, isCover ? 0 : 16)
            .ignoresSafeArea(edges: isCover ? .vertical : [])
            .id(safePage)
            .transition(transition)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)

        return ZStack {
            if isSplit { stage.ignoresSafeArea(edges: isCover ? .vertical : []).clipped() } else { stage }
            // Leaf gesture layer keeps touches and gesture state updates from invalidating slide bodies
            StoryStepLayer(safePage: safePage, activeSlide: activeSlide, session: session, gesture: gesture, go: step, start: start) { dismiss() }
                // VoiceOver's double-tap would land here and step slides; it has the scroll action and controls instead
                .allowsHitTesting(!voiceOver)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            ReplayStoryTopBar(
                count: slides.count, page: safePage, slide: activeSlide, year: story.year, palette: palette, go: step, start: start
            ) { dismiss() }
        }
        .overlay(alignment: .bottom) { ToastView().padding(.bottom, 8) }
        // Measured inside the bottom inset so stacked finale controls update stage compact mode cleanly
        .onGeometryChange(for: Bool.self) { $0.size.height - 88 < 560 } action: { if compactHeight != $0 { compactHeight = $0 } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ReplayStoryControls(slides: slides, page: safePage, palette: palette, go: step, start: start)
        }
        .onGeometryChange(for: HorizontalSpan.self) { proxy in
            let frame = proxy.frame(in: .global)
            return HorizontalSpan(minX: frame.minX, width: frame.width)
        } action: { gesture.minX = $0.minX; gesture.width = $0.width }
    }

    /// Local iPad keyboard handlers absorb Space so the app's global shortcut never desyncs soundtrack playback
    private func keyboardShortcuts(slides: [ReplayStorySlide], safePage: Int, activeSlide: ReplayStorySlide) -> some View {
        let isRTL = layoutDirection == .rightToLeft
        return ZStack {
            Button { stepKey(slides: slides, safePage: safePage, activeSlide: activeSlide, delta: isRTL ? 1 : -1) } label: { EmptyView() }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button { stepKey(slides: slides, safePage: safePage, activeSlide: activeSlide, delta: isRTL ? -1 : 1) } label: { EmptyView() }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button { dismiss() } label: { EmptyView() }
                .keyboardShortcut(.escape, modifiers: [])
            Button { handleSpaceKey(slides: slides, safePage: safePage, activeSlide: activeSlide) } label: { EmptyView() }
                .keyboardShortcut(.space, modifiers: [])
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func stepKey(slides: [ReplayStorySlide], safePage: Int, activeSlide: ReplayStorySlide, delta: Int) {
        if delta > 0, activeSlide == .cover { startFromCover(slides: slides, safePage: safePage) } else { go(to: safePage + delta, in: slides, haptic: true) }
    }

    private func handleSpaceKey(slides: [ReplayStorySlide], safePage: Int, activeSlide: ReplayStorySlide) {
        if activeSlide == .cover { startFromCover(slides: slides, safePage: safePage) } else if activeSlide != .finale { session.userPaused.toggle() }
    }

    /// The one way off the cover for taps, keys, VoiceOver and the Start pill
    private func startFromCover(slides: [ReplayStorySlide], safePage: Int) {
        guard safePage + 1 < slides.count else { return }
        session.userPaused = false
        session.highlightHaptic += 1
        go(to: safePage + 1, in: slides, haptic: false)
        AccessibilityNotification.ScreenChanged(nil).post()
    }

    private func go(to index: Int, in slides: [ReplayStorySlide], haptic: Bool) {
        let clamped = min(max(index, 0), slides.count - 1)
        guard clamped != page else { return }
        gesture.direction = clamped >= page ? .forward : .backward
        let targetSlide = slides[clamped]
        paletteCache.setActiveAnchor(StorySlidePalette.anchorArtworkURL(for: targetSlide, story: story))
        session.resetSlide(
            to: targetSlide,
            running: session.canRun(targetSlide, isLast: clamped >= slides.count - 1, voiceOver: voiceOver, active: scenePhase == .active)
        )
        withAnimation(StoryMotion.slideChange(instant: reduceMotion || app.player.savingPower)) { page = clamped }
        if targetSlide == .persona { session.highlightHaptic += 1 } else if haptic { session.stepHaptic += 1 }
    }

    /// Featured artwork echoed on iPhone Duo's secondary pane, nil on data-only slides for quiet negative space
    private static func featuredArtwork(for slide: ReplayStorySlide, in story: ReplayYearStory) -> String? {
        switch slide {
        case .totals, .rhythm, .consistency, .persona: nil
        default: StorySlidePalette.anchorArtworkURL(for: slide, story: story)
        }
    }
}

/// Reads the live step direction during removal so reversing direction never collides outgoing and incoming slides
private struct StorySlideTransition: Transition {
    let box: GestureBox
    let instant: Bool
    let isRTL: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        if instant {
            content.opacity(phase.isIdentity ? 1 : 0)
        } else {
            let sign: CGFloat = (box.direction == .forward ? 1 : -1) * (isRTL ? -1 : 1)
            let offsetX: CGFloat = phase == .willAppear ? 20 * sign : (phase == .didDisappear ? -16 * sign : 0)
            let scale: CGFloat = phase == .willAppear ? 0.98 : (phase == .didDisappear ? 0.985 : 1)
            content.opacity(phase.isIdentity ? 1 : 0).offset(x: offsetX).scaleEffect(scale)
        }
    }
}

/// Isolated touch layer so tap, hold-pause and swipe-down gestures never re-evaluate the active slide
private struct StoryStepLayer: View {
    /// Longer than this is a press-and-hold pause rather than a navigation tap
    private static let tapTime: TimeInterval = 0.25

    let safePage: Int
    let activeSlide: ReplayStorySlide
    let session: StorySessionState
    let gesture: GestureBox
    let go: (_ index: Int, _ haptic: Bool) -> Void
    let start: () -> Void
    let close: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    /// Reset by SwiftUI should the system claim the touch, which never ends the drag
    @GestureState private var touching = false

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(stepGesture)
            .onChange(of: touching) { _, isTouching in
                guard !isTouching else { return }
                if session.held { session.held = false }
                if gesture.offsetY != 0, !gesture.dismissing {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.18)) { gesture.offsetY = 0 }
                }
            }
            .onDisappear {
                if session.held { session.held = false }
                if gesture.offsetY != 0, !gesture.dismissing { gesture.offsetY = 0 }
            }
    }

    /// Leading third back, trailing two thirds forward, hold pauses, swipe down dismisses with a rubber-band feel
    private var stepGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($touching) { _, isTouching, _ in isTouching = true }
            .onChanged { drag in
                if !session.held {
                    gesture.pressed = ProcessInfo.processInfo.systemUptime
                    session.held = true
                }
                let move = drag.translation
                if move.height > 12, move.height > abs(move.width) * 1.2 {
                    gesture.offsetY = (move.height - 12) * 0.65
                } else if gesture.offsetY != 0 {
                    gesture.offsetY = 0
                }
            }
            .onEnded { drag in
                let tapped = ProcessInfo.processInfo.systemUptime - gesture.pressed < Self.tapTime
                session.held = false
                let move = drag.translation
                if move.height > 80 || drag.predictedEndTranslation.height > 160, move.height > abs(move.width) {
                    gesture.dismissing = true
                    close()
                    return
                }
                let minX = gesture.minX
                let width = gesture.width
                if tapped, abs(move.width) < 10, abs(move.height) < 10, minX...(minX + width) ~= drag.location.x {
                    let isBack = layoutDirection == .rightToLeft ? drag.location.x > minX + width * 0.7 : drag.location.x < minX + width * 0.3
                    if isBack {
                        go(safePage - 1, true)
                    } else if activeSlide == .cover {
                        start()
                    } else {
                        go(safePage + 1, true)
                    }
                }
            }
    }
}

/// Only the drag offset is observed and only `DismissDrag` reads it, so drags and geometry skip the story's body
@Observable
private final class GestureBox {
    @ObservationIgnored var minX: CGFloat = 0
    @ObservationIgnored var width: CGFloat = 0
    @ObservationIgnored var pressed: TimeInterval = ProcessInfo.processInfo.systemUptime
    /// Set once a swipe dismisses, so the leaving cover never springs back
    @ObservationIgnored var dismissing = false
    /// Read live by `StorySlideTransition` so direction reversals never animate outgoing slides backwards
    @ObservationIgnored var direction: ReplayStory.StepDirection = .forward
    var offsetY: CGFloat = 0
}

/// Swipe-down offset and shrink for the whole story
private struct DismissDrag: ViewModifier {
    let box: GestureBox

    func body(content: Content) -> some View {
        content.offset(y: box.offsetY).scaleEffect(max(0.92, 1 - box.offsetY / 1600))
    }
}

/// Owns a slide's local entrance trigger so outgoing slides never reset mid-transition
private struct StorySlideHost: View {
    let slide: ReplayStorySlide
    let story: ReplayYearStory
    let palette: StorySlidePalette
    let onReveal: () -> Void
    @State private var revealed: Bool

    init(slide: ReplayStorySlide, story: ReplayYearStory, palette: StorySlidePalette, alreadyRevealed: Bool, onReveal: @escaping () -> Void) {
        self.slide = slide
        self.story = story
        self.palette = palette
        self.onReveal = onReveal
        _revealed = State(initialValue: alreadyRevealed)
    }

    var body: some View {
        StorySlideStage(slide: slide, story: story, palette: palette, shown: revealed)
            // Defer by one task turn so the initial unrevealed frame mounts before staggered springs fire
            .task {
                guard !revealed else { return }
                revealed = true
                onReveal()
            }
    }
}

/// Atmospheric featured cover shown on iPhone Duo's secondary split pane, clipped clear of the hinge
private struct StoryFoldEcho: View {
    let url: String?
    let palette: StorySlidePalette

    var body: some View {
        ZStack {
            if let url {
                StoryRadialGlow(color: palette.glowColour, radius: 170, opacity: 0.32, startRadius: 12)
                StoryArtworkSlot(url: url, size: 220, cornerRadius: 20, tier: ImagePipeline.cardEdge, shadow: true)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
