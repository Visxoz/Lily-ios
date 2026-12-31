import SwiftUI
import YTMCore

extension AppModel {
    func showDeferredHome() {
        guard homeDeferred else { return }
        homeDeferred = false
        // If the account is still opening, start() will pick this up
        if accountGeneration > 0 { _ = warmHome() }
    }

    private func warmHome() -> Task<Page, any Error>? {
        guard tab == .home, pageCache[.home] == nil, UIApplication.shared.applicationState != .background else { return nil }
        let load = Task { try await fetchPage(.home) }
        // The public charts can load alongside the player
        return isSignedIn ? load : nil
    }

    /// A page can finish loading after we've left the app
    var skipsPrefetch: Bool {
        player.downloads.online != true || player.downloads.metered || player.downloads.constrained
            || player.savingPower || UIApplication.shared.applicationState == .background
    }

    /// Signed in, Home's feed is asked for at once and the launch's other requests wait for it (two seconds at most).
    func start() async {
        // Registered synchronously at launch so early song taps never miss pass renewal
        LyricsHub.useCheck { await PassCheck.run(.lyrics) }
        // Only Lossless puts a tap on a card, lyrics stay out of sight
        Monochrome.useCheck { await PassCheck.run(.monochrome, over: self) } clear: { PassCheck.forget(.monochrome) }
        guard (try? await GoogleAuth.waitForUnlock()) != nil else { return }
        Task { await loadSettings() }
        let signedIn = await api.auth.isSignedIn
        if isSignedIn != signedIn { isSignedIn = signedIn }
        Task {
            await locals.load()
            offerPlaylistsToSiri()
        }
        // Before the load, which belongs to the generation it starts in.
        accountGeneration += 1
        pageGeneration += 1
        // Read from here, once the sign-in is known, an answer that came before waits in the stream
        Task { [lost = api.auth.signInLost] in
            for await _ in lost { await checkSignIn() }
        }
        renewSignInWhenDue(after: Self.renewSignInAfter)
        let home = homeDeferred ? nil : warmHome()
        if isSignedIn { Task { await showLastRun() } }
        let homeSettled = Task { await Self.settled(home, within: .seconds(2)) }
        // The player's warm-up handles Premium once Home has had a head start
        await player.start(
            after: { await homeSettled.value },
            // Signed out, Home is the charts, with no more pages behind them.
            downloadsAfter: { if home != nil { try? await Task.sleep(for: Self.downloadsAfterHome) } }
        )
        setHasCurrent(player.current != nil)
        isRestored = true
        // Read in the same turn, before a waiting action, link or Spotlight item wakes and finishes, not for a Siri launch
        let quiet = UIApplication.shared.applicationState != .background && pendingActions == 0
        if settings.value.resumeOnOpen, quiet, !player.isPlaying, player.jam == nil {
            player.setPaused(false)
        }
        // Only now, as before the restore there is no song and the widget would be cleared on every launch
        Task { await feedWidget() }
        Task { await startDiscord() }
        // Before the update check, which would replace the cached notes with the newest release's
        await showWhatsNew(quiet: quiet)
        await homeSettled.value
        Task { await warmHistory() }
        async let accountRefresh: Void = refreshAccount()
        async let updateCheck = AppRelease.hasUpdate()
        _ = await accountRefresh
        let update = await updateCheck
        if hasUpdate != update { hasUpdate = update }
    }

    /// Retries stores that could not be read while locked at launch, skipping once unlocked and loaded
    func reloadLockedStoresIfNeeded() {
        guard needsLockedStoreRetry, UIApplication.shared.isProtectedDataAvailable, lockedStoreReload == nil else { return }
        lockedStoreReload = Task {
            defer { lockedStoreReload = nil }
            async let settingsLoad: Void = settings.isLoaded ? () : loadSettings()
            async let replayLoad: Void = player.replay.load()
            async let historyLoad: Void = history.load()
            async let filesLoad: Void = player.files.load()
            async let downloadsLoad: Void = player.downloads.loadIndex()
            async let episodesLoad: Void = player.loadEpisodes()
            async let lyricsLoad: Void = player.loadLyricsPicks()
            async let automixLoad: Void = player.loadAutomix()
            async let segmentsLoad: Void = player.loadSegments()
            async let versionsLoad: Void = player.loadVersionPicks()
            _ = await (settingsLoad, replayLoad, historyLoad, filesLoad, downloadsLoad, episodesLoad, lyricsLoad, automixLoad, segmentsLoad, versionsLoad)
            if UIApplication.shared.isProtectedDataAvailable, settings.isLoaded, history.isLoaded {
                needsLockedStoreRetry = false
            }
        }
    }

    /// Also on return, in case the phone was locked at launch.
    func loadSettings() async {
        await settings.load()
        // Leaves Home only if nothing else picked a tab while the file was read
        let start = AppTab(settings.value.startTab)
        if tab == .home, start != .home { tab = start }
    }

    /// Once, on the first launch after an update, if an earlier check cached that release's notes, never on a fresh install
    private func showWhatsNew(quiet: Bool) async {
        guard let version = AppRelease.version else { return }
        let last = UserDefaults.standard.string(forKey: Self.lastVersionKey)
        guard last != version else { return }
        if last != nil, let notes = await AppRelease.notes(), notes.version == version {
            // Left for the next launch when nobody's looking, or something else has the screen
            guard quiet, sheet == nil, pendingActions == 0, UIApplication.shared.applicationState != .background else { return }
            sheet = .whatsNew(version: version, notes: notes.text)
        }
        UserDefaults.standard.set(version, forKey: Self.lastVersionKey)
    }

    /// Runs only while signed in, so it rests signed out, and each account change rearms it
    func renewSignInWhenDue(after delay: Duration = .zero) {
        renewal.take()?.cancel()
        guard isSignedIn else { return }
        renewal = Task { [api] in
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                // Across launches too, as RotateCookies answers 429 to renewals close together.
                let due = await api.auth.renewalDue(every: Self.renewSignInEvery)
                if due > .zero {
                    try? await Task.sleep(for: due, tolerance: .seconds(120))
                } else {
                    await api.renewSignIn()
                }
            }
        }
    }

    /// The account's name and picture, and Library, as the last run saw them, while fresh ones load.
    private func showLastRun() async {
        let generation = accountGeneration
        await settings.load()
        if generation == accountGeneration, account == nil { account = settings.value.account }
        await seedLibrary()
    }

    /// Not a task group, which would wait out `load` all the same.
    private nonisolated static func settled(_ load: Task<Page, any Error>?, within limit: Duration) async {
        guard let load else { return }
        await waitWithTimeout(limit) { _ = try? await load.value }
    }

    /// Runs `work` up to `limit`, cancelling the timer once it finishes and the wait if the limit hits first
    nonisolated static func waitWithTimeout(_ limit: Duration, _ work: @escaping @Sendable () async -> Void) async {
        let (done, finish) = AsyncStream.makeStream(of: Void.self)
        let runner = Task {
            await work()
            finish.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            finish.finish()
        }
        for await _ in done {}
        runner.cancel()
        timer.cancel()
    }

    private static let lastVersionKey = "Lily.lastVersion"
}
