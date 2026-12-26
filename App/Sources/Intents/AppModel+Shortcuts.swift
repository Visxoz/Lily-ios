import Foundation
import Observation
import YTMCore

/// What Home Screen quick actions, Siri and Shortcuts ask of the app
enum AppAction {
    /// An empty phrase opens the field ready to type
    case search(String)
    case downloads, play, pause, playPause, next, previous, likedSongs, shuffleDownloads, likeCurrent
    case sleepTimer(minutes: Int)
    /// A lily:// link or a Spotlight result
    case link(LinkDestination)

    /// A quick action's type, as `Info.plist` names it
    init?(shortcut type: String) {
        switch type {
        case "search": self = .search("")
        case "downloads": self = .downloads
        case "play": self = .play
        default: return nil
        }
    }
}

extension AppModel {
    /// For quick actions and intents, which live outside SwiftUI's environment
    static let shared = AppModel()

    /// The one way in for quick actions and intents, returning any refusal
    func perform(_ action: AppAction) async -> LocalizedStringResource? {
        pendingActions += 1
        defer { pendingActions -= 1 }
        // On a cold launch, waits for the restored song and recent searches
        if !isRestored {
            for await restored in Observations({ self.isRestored }) where restored { break }
        }
        guard !Task.isCancelled else { return nil }
        switch action {
        case .search(let phrase):
            if sheet != nil { sheet = nil }
            if tab != .search { tab = .search }
            let stack = navigation(for: .search)
            if !stack.routes.isEmpty { stack.routes.removeAll() }
            requestedSearch = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            return nil
        case .downloads:
            if sheet != nil { sheet = nil }
            if tab != .library { tab = .library }
            let stack = navigation(for: .library)
            if stack.routes != [.downloads] { stack.routes = [.downloads] }
            return nil
        case .link(let link):
            open(link)
            return nil
        case .likedSongs:
            guard isSignedIn, case .playlist(let id) = Route.likedSongs else { return "Sign in to Lily to play your liked songs." }
            // Awaited so playback starts before the system may suspend a background launch
            await player.play(Card(kind: .playlist, id: id, title: String(localized: "Liked music")))
            return nil
        case .shuffleDownloads:
            // Nil while the phone is locked, as the index is then unreadable
            guard let tracks = player.downloads.downloadedTracks else { return "Unlock your phone to play your downloads." }
            guard !tracks.isEmpty else { return "Nothing is downloaded in Lily." }
            guard player.play(tracks, shuffle: true) else { return "Every song here is blocked or filtered out" }
            return nil
        case .play: player.setPaused(false)
        case .pause: player.setPaused(true)
        case .playPause: player.togglePlayPause()
        case .next: player.next()
        case .previous: player.previous()
        case .likeCurrent:
            guard isSignedIn else { return "Sign in to change your library." }
            // Rating it again would take the like back
            if let track = player.current, rating(of: track) != .like { rate(track, .like) }
        case .sleepTimer(let minutes):
            // Only over something queued, as the refusal below says
            if player.current != nil { player.setSleepTimer(.at(.now.addingTimeInterval(Double(minutes) * 60))) }
        }
        // Written before the intent ends, as the system then redraws a widget whose button ran it
        await showInWidget()?.value
        // Each does nothing with nothing queued, which only needs saying
        guard player.current == nil else { return nil }
        switch action {
        // These reach a host playing for the whole Jam
        case .play, .pause, .playPause, .next, .previous:
            if player.jam?.hostState != nil { return nil }
        default: break
        }
        return "Nothing is queued in Lily."
    }

    /// A song plays, a page opens on the tab in view
    func open(_ link: LinkDestination) {
        switch link {
        case .jam(let invite): present(.joinJam(invite))
        case .song(let id, let start): Task { await player.play(songId: id, at: start) }
        case .page(let route): open(route)
        }
    }
}
