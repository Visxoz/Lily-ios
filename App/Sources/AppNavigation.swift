import Foundation
import Observation
import YTMCore

enum AppSheet: Identifiable, Hashable {
    case nowPlaying
    case settings
    case signIn
    case spotifySignIn
    case addToPlaylist([Track])
    case credits(Track)
    case versions(Track)
    case sleepTimer
    case moveToFolder(Card)
    /// Files Library's playlists in the folder
    case fillFolder(UUID)
    case importPlaylist(PlaylistFile)
    case importFromSpotify
    case importHistory(HistoryImport)
    case addFiles(PickedFiles)
    case whatsNew(version: String, notes: String)

    var id: Self { self }
}

enum AppTab: Hashable, CaseIterable {
    case home, explore, library, history, search

    init(_ start: StartTab) {
        self = switch start {
        case .home: .home
        case .explore: .explore
        case .library: .library
        case .history: .history
        }
    }
}

@Observable
final class TabNavigation {
    var routes: [Route] = []
    /// The tab bar and mini player shrunk while a page scrolls, here so a flip redraws those two alone
    var compact = false
}
