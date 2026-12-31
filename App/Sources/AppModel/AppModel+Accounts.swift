import Foundation
import SwiftUI
import YTMAudio
import YTMCore
import YTMPlayback

extension AppModel {
    /// Paused first, so the old account's song doesn't play on into the new one.
    func switchAccount(to id: UUID) async {
        player.leaveJam()
        player.setPaused(true)
        await sendHeldEdits()
        guard await api.auth.activate(id) else { return }
        await accountChanged()
    }

    /// The active login by default, which signs out of it with the next one taking over.
    func removeAccount(_ id: UUID? = nil) async {
        let auth = api.auth
        if let id, await auth.activeID != id {
            await auth.remove(id)
            return
        }
        await signOut()
    }

    /// Once per login, shared by Settings and its search copy, as a login's channels don't change with the one picked
    func loadChannels(for login: UUID) {
        guard channels?.login != login else { return }
        channelsLoad?.cancel()
        channels = (login: login, list: [])
        channelsLoad = Task {
            let found = try? await api.channels()
            // Not the generation, which the switch that asked for these bumps after asking
            let still = await api.auth.activeID == login
            guard !Task.isCancelled else { return }
            // A failure, or a switch meanwhile making these another login's, is fetched again next time
            channels = still ? found.map { (login: login, list: $0) } : nil
        }
    }

    /// `page` nil is the login's own channel.
    func chooseChannel(_ page: String?) async {
        player.leaveJam()
        player.setPaused(true)
        await sendHeldEdits()
        guard await api.auth.choose(page: page) else { return }
        await accountChanged()
    }

    private static let accountCheckedAtKey = "Lily.accountCheckedAt"

    private static let accountRefreshEvery: TimeInterval = 24 * 60 * 60

    /// A signed-out menu leaves the sign-in to `checkSignIn`, which its answer sets off.
    func refreshAccount(force: Bool = false) async {
        guard isSignedIn else {
            if account != nil { account = nil }
            return
        }
        await settings.load()
        // Taken first, so a switch meanwhile doesn't file this answer under the new login
        let session = await api.auth.activeID
        if !force, let saved = settings.value.account,
           let checked = UserDefaults.standard.object(forKey: Self.accountCheckedAtKey) as? Date {
            let age = Date.now.timeIntervalSince(checked)
            if age >= 0, age < Self.accountRefreshEvery {
                if account == nil { account = saved }
                await api.auth.remember(saved, for: session)
                await player.followRatingAccount()
                return
            }
        }
        let generation = accountGeneration
        let found: Account?
        do {
            found = try await api.account()
        } catch {
            // YouTube couldn't be asked, which says nothing of the sign-in.
            return
        }
        // Before the check, which then also covers this wait, the login's ID keeps it off another
        if let found { await api.auth.remember(found, for: session) }
        guard generation == accountGeneration else { return }
        // Kept for the next start, with the pins as this account's, written only as they change.
        if let found {
            var kept = settings.value
            // A switch clears it first, so one still here is this login's
            if let saved = kept.account { player.downloads.accountRenamed(from: saved, to: found) }
            kept.account = found
            kept.keepPins(for: found)
            if kept != settings.value { settings.value = kept }
            UserDefaults.standard.set(Date.now, forKey: Self.accountCheckedAtKey)
        }
        if account != found { account = found }
        await player.followRatingAccount()
    }

    /// Once YouTube answers a signed-in request as signed out: checks the cookie, as a session can end at any time.
    func checkSignIn() async {
        // An answer to a request sent before the cookie was removed.
        guard isSignedIn else { return }
        let generation = accountGeneration
        var valid = await api.isSessionValid()
        // A stale cookie may only need renewing.
        if valid == false {
            await api.renewSignIn()
            valid = await api.isSessionValid()
        }
        // Signing in or out meanwhile makes the answer another account's.
        guard generation == accountGeneration else { return }
        if valid == false {
            // With another login taking over, the switch shows its own toast
            if await !signOut(quietly: true) { showToast("YouTube signed you out") }
            return
        }
        // A renewed session has its name and picture back.
        if account == nil { await refreshAccount(force: true) }
        // Answers arriving meanwhile wait, so the cookie isn't checked at each.
        try? await Task.sleep(for: Self.signInRecheckAfter)
    }

    private func dropPages() {
        pageCache.removeAll()
        historyCache = nil
        pageLoads.values.forEach { $0.cancel() }
        pageLoads.removeAll()
        pageRefreshes.values.forEach { $0.cancel() }
        pageRefreshes.removeAll()
        homeArtPrefetch.take()?.cancel()
        // Another account's or language's
        if !homeChips.isEmpty { homeChips = [] }
        if homeMood != nil { homeMood = nil }
        pageGeneration += 1
    }

    func contentLocaleChanged(language: String?, region: String?) {
        let changed = api.setContentLocale(language: language, region: region)
        guard dropSavedPagesOfOtherLocale(language: language, region: region) else { return }
        dropPages()
        // Neither reported is a change since the last launch, which may be the language
        if changed.language || !changed.region { libraryArtistsChanged(songs: true) }
    }

    /// Drops everything the last account loaded. `quietly`, as for a rejected sign-in, skips the toast and tab switch.
    func accountChanged(quietly: Bool = false) async {
        // First, so the last account's pins are gone before anything waits.
        if account != nil { account = nil }
        UserDefaults.standard.removeObject(forKey: Self.accountCheckedAtKey)
        cancelUpload()
        await api.forgetVisitorData()
        let signedIn = await api.auth.isSignedIn
        if isSignedIn != signedIn { isSignedIn = signedIn }
        renewSignInWhenDue()
        // It may be another account's.
        if settings.value.account != nil { settings.value.account = nil }
        api.forgetSavedPages()
        Spotlight.showPlaylists([])
        dropPages()
        offerPlaylistsToSiri(switching: true)
        libraryArtistsChanged(songs: true)
        if libraryArtists != nil { libraryArtists = nil }
        radarRefresh.take()?.cancel()
        radarRefreshedAt = nil
        if releaseRadar != nil { releaseRadar = nil }
        if radarRead { radarRead = false }
        if radarOffline { radarOffline = false }
        // A held delete the old account never sends would keep its guard forever
        if !libraryEdits.isEmpty { libraryEdits.removeAll() }
        accountGeneration += 1
        if !quietly {
            if sheet != nil { sheet = nil }
            showToast(isSignedIn ? "Signed in" : "Signed out")
            let target: AppTab = isSignedIn ? .library : .home
            if tab != target { tab = target }
            let stack = navigation(for: tab)
            if !stack.routes.isEmpty { stack.routes.removeAll() }
        }
        await player.accountDidChange()
        await refreshAccount(force: true)
    }

    /// Another login taking over is a switch, paused and shown as one, so only the last can go quietly
    @discardableResult
    func signOut(quietly: Bool = false) async -> Bool {
        player.leaveJam()
        // Not when quiet, as YouTube has already refused the cookie
        if !quietly { await sendHeldEdits() }
        await api.auth.signOut()
        let handsOver = await api.auth.isSignedIn
        // Uploads play only signed in
        if handsOver || player.current?.isUpload == true { player.setPaused(true) }
        await accountChanged(quietly: quietly && !handsOver)
        return handsOver
    }

    /// Flushes any debounced Keychain cookie rotations under a short background assertion so iOS doesn't suspend mid-write
    func flushAuthInBackground() {
        authFlushTime.end()
        authFlushTime = UIApplication.shared.beginBackgroundTask(withName: "AuthFlush") { [weak self] in
            self?.authFlushTime.end()
        }
        let started = authFlushTime
        Task { [api] in
            await api.auth.flush()
            authFlushTime.end(matching: started)
        }
    }
}
