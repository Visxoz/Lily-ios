import Foundation
import Observation
import YTMCore

/// What Home Screen quick actions, Siri and Shortcuts ask of the app
enum AppAction {
    /// An empty phrase opens the field ready to type
    case search(String)
    case downloads, play, pause, next, previous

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
    /// The one model, which quick actions and intents reach outside SwiftUI's environment
    static let shared = AppModel()

    /// Quick actions' and intents' one way in, returning why nothing was done if it wasn't
    func perform(_ action: AppAction) async -> LocalizedStringResource? {
        // On a cold launch the restored song, and the recent searches a search adds to, wait for the player's start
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
        case .next: player.next()
        case .previous: player.previous()
        }
        // Each does nothing with nothing queued, which only needs saying
        guard player.current == nil else { return nil }
        return "Nothing is queued in Lily."
    }
}
