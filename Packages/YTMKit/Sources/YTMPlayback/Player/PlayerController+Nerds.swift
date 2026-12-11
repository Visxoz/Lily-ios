import YTMAudio
import YTMCore

/// Where the song playing is read from
public enum AudioSource: Sendable {
    case streaming, cachedCopy, download, yourFile
}

extension PlayerController {
    /// The engine's word on the song playing, nil until its header's read or once the song's moved on
    public func playingDetails() async -> (format: PlayingFormat, source: AudioSource)? {
        guard let id = playback.itemID, let url = stream?.url else { return nil }
        // Checked again after the hop, so a skip meanwhile never pairs this song's format with the next one's stream
        guard let format = await audio.playingFormat(of: id), id == playback.itemID else { return nil }
        let source: AudioSource = files.holds(url) ? .yourFile : downloads.holds(url) ? .download : format.fromCopy ? .cachedCopy : .streaming
        return (format, source)
    }

    /// The client whose URL is serving the bytes now, a refresh's over the one the song opened with
    public var servingClient: String? {
        if let id = playback.itemID, let fresh = refreshedClients[id] { return fresh }
        return stream?.client ?? stream?.webClient
    }
}
