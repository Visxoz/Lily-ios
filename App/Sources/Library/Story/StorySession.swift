import SwiftUI
import YTMCore

/// Isolated playback, pause, chrome dimming and export state so interactions never re-evaluate slide bodies
@Observable
final class StorySessionState {
    var held = false
    var chromeDimmed = false
    var userPaused = false
    /// Elapsed seconds on the current slide before the active run started
    var shown: TimeInterval = 0
    /// Monotonic uptime when the current slide last resumed running
    var since: TimeInterval = ProcessInfo.processInfo.systemUptime
    /// Running flag synced alongside `shown` and `since` so no frame mixes stale timestamps
    var ticking = false
    /// Bumped on every slide change or resume so the Core Animation progress bar restarts cleanly
    var runToken = 0
    var exporting: ReplayStoryControls.Export?
    private var activeSlide: ReplayStorySlide
    /// Guards one-time soundtrack start across Duo fold rebuilds
    @ObservationIgnored var soundtrackStarted = false
    var stepHaptic = 0
    var highlightHaptic = 0

    /// True whenever Slide 1's kinetic cover wall should freeze immediately, ignoring the pause the cover can't show
    var marqueePaused: Bool { held || exporting != nil || activeSlide != .cover }

    init(initialSlide: ReplayStorySlide) {
        activeSlide = initialSlide
    }

    /// The one rule for whether `slide`'s timer runs, shared by stepping and the driver
    func canRun(_ slide: ReplayStorySlide, isLast: Bool, voiceOver: Bool, active: Bool) -> Bool {
        slide != .cover && slide != .finale && !isLast && !held && !userPaused && exporting == nil && !voiceOver && active
    }

    /// Folds elapsed monotonic time into `shown` on pause and stamps a fresh start on resume
    func syncRunning(_ running: Bool) {
        guard ticking != running else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if running {
            since = now
            runToken += 1
        } else {
            shown += max(0, now - since)
        }
        ticking = running
    }

    /// Resets slide timing synchronously on step so the progress bar mounts in one pass
    func resetSlide(to slide: ReplayStorySlide, running: Bool) {
        activeSlide = slide
        shown = 0
        since = ProcessInfo.processInfo.systemUptime
        ticking = running
        runToken += 1
    }
}

/// Zero-layout observer owning timers, chrome dimming, haptics, palette warming, lookahead and export tasks
struct StorySessionDriver: View {
    private struct Countdown: Equatable {
        let page: Int
        let running: Bool
    }

    private struct PaletteKey: Equatable {
        let page: Int
        let active: Bool
        let online: Bool
    }

    private struct PrefetchKey: Equatable {
        let page: Int
        let active: Bool
        let online: Bool
        let skipsPrefetch: Bool
    }

    let session: StorySessionState
    let story: ReplayYearStory
    let artworkTiers: [String: Int]
    let slides: [ReplayStorySlide]
    let safePage: Int
    let activeSlide: ReplayStorySlide
    let paletteCache: StoryPaletteCache
    let fallbackAccent: RGB
    let advance: (Int) -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        let busy = session.exporting != nil
        let isOnline = app.player.downloads.online != false
        let running = session.canRun(activeSlide, isLast: safePage >= slides.count - 1, voiceOver: voiceOver, active: scenePhase == .active)
        let paletteActive = scenePhase != .background
        let prefetchActive = scenePhase == .active && !session.userPaused && !session.held && !busy
        let skipsPrefetch = app.skipsPrefetch

        Color.clear
            .allowsHitTesting(false)
            .onAppear {
                guard !session.soundtrackStarted else { return }
                session.soundtrackStarted = true
                app.player.beginStorySoundtrack(Self.soundtrackTracks(from: story))
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    app.player.setStorySoundtrackBackgrounded(true)
                } else if phase == .active {
                    app.player.setStorySoundtrackBackgrounded(false)
                }
            }
            .haptic(.skip, trigger: session.stepHaptic)
            .haptic(.play, trigger: session.highlightHaptic)
            // Wait past tap threshold before dimming chrome so quick taps never flicker
            .task(id: session.held) {
                if session.held {
                    try? await Task.sleep(for: .milliseconds(250))
                    if !Task.isCancelled, session.held {
                        withAnimation(reduceMotion ? nil : Theme.normal) { session.chromeDimmed = true }
                    }
                } else {
                    withAnimation(reduceMotion ? nil : Theme.fast) { session.chromeDimmed = false }
                }
            }
            .onChange(of: running, initial: true) { _, isRunning in
                session.syncRunning(isRunning)
                app.storyRunning = isRunning
            }
            .task(id: Countdown(page: safePage, running: running)) {
                guard running else { return }
                let expectedPage = safePage
                try? await Task.sleep(for: .seconds(max(0, StoryMotion.pageDuration - session.shown)))
                guard !Task.isCancelled, !session.held, !session.userPaused, session.exporting == nil else { return }
                advance(expectedPage)
            }
            .task(id: PaletteKey(page: safePage, active: paletteActive, online: isOnline)) {
                guard paletteActive else { return }
                await paletteCache.warm(
                    slide: activeSlide, story: story, plan: artworkTiers,
                    fallbackAccent: fallbackAccent, online: isOnline
                )
            }
            .task(id: PrefetchKey(page: safePage, active: prefetchActive, online: isOnline, skipsPrefetch: skipsPrefetch)) {
                guard prefetchActive else { return }
                await StoryArtworkPrefetcher.prefetchWindow(
                    story: story, around: safePage, plan: artworkTiers, skip: skipsPrefetch,
                    online: isOnline, paletteCache: paletteCache
                )
            }
            .task(id: session.exporting) {
                guard let exporting = session.exporting else { return }
                await exporting.run(
                    story: story, plan: artworkTiers, paletteCache: paletteCache, fallbackAccent: fallbackAccent, app: app
                )
                session.exporting = nil
            }
    }

    private static func soundtrackTracks(from story: ReplayYearStory) -> [Track] {
        let top = story.topSongs.prefix(5).map(\.track)
        if !top.isEmpty { return top }
        var seen = Set<String>()
        return [story.openingTrack?.track, story.biggestDay?.topTrack?.track].compactMap { track in
            guard let track, seen.insert(track.id).inserted else { return nil }
            return track
        }
    }
}
