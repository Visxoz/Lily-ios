import Foundation
import Observation

/// What Home Screen quick actions, Siri and Shortcuts ask of the app
enum AppAction {
    /// An empty phrase opens the field ready to type
    case search(String)
    case downloads, play, pause, playPause, next, previous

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
        // On a cold launch, waits for the restored song and recent searches
        for await restored in Observations({ self.isRestored }) where restored { break }
        guard !Task.isCancelled else { return nil }
        switch action {
        case .search(let phrase):
            sheet = nil
            tab = .search
            navigation(for: .search).routes.removeAll()
            requestedSearch = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            return nil
        case .downloads:
            sheet = nil
            tab = .library
            navigation(for: .library).routes = [.downloads]
            return nil
        case .play: player.setPaused(false)
        case .pause: player.setPaused(true)
        case .playPause: player.togglePlayPause()
        case .next: player.next()
        case .previous: player.previous()
        }
        // Written before the intent ends, as the system then redraws a widget whose button ran it
        await showInWidget()?.value
        // Each does nothing with nothing queued, which only needs saying
        guard player.current == nil else { return nil }
        return "Nothing is queued in Lily."
    }
}
