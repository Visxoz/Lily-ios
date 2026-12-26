import Foundation

public enum AudioFailure: Error, Equatable, Sendable {
    /// Every retry answered, never with the song's bytes
    case download
    /// The connection stopped answering and stayed gone a minute.
    case dropped
    /// The server kept refusing the stream, even at a fresh URL.
    case refused
    /// The file is not Opus in WebM, AAC or ALAC in MP4 or FLAC, or has more than two channels
    case unsupported
    /// The file broke off or its container makes no sense.
    case damaged
    /// The audio cache could not be written.
    case storage
    case silent
    /// A pinned file's host now resolves off the public internet
    case notPublic
    case microphone

    public var message: String {
        switch self {
        case .download: String(localized: "The song couldn't be downloaded. Check your connection and try again.")
        case .dropped: String(localized: "Lost the connection.")
        case .refused: String(localized: "YouTube refused to send this song.")
        case .unsupported: String(localized: "This song's audio format isn't supported.")
        case .damaged: String(localized: "This song's audio is damaged.")
        case .storage: String(localized: "There's no room to store this song. Free some space and try again.")
        case .silent: String(localized: "The song ended before it played.")
        case .notPublic: String(localized: "The audio's address isn't public.")
        case .microphone: String(localized: "The microphone couldn't be used. Another app may be using it.")
        }
    }
}
