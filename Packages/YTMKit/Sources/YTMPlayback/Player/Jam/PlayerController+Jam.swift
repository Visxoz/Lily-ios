import Foundation
import YTMCore

public struct Jam: Equatable, Sendable {
    public enum Status: Sendable {
        case connecting, waiting, connected, reconnecting, hostAway
    }

    public let isHost: Bool
    public internal(set) var awaitingApproval: Bool
    public internal(set) var localSlot: UInt8?
    public internal(set) var status: Status
    public internal(set) var members: [JamMember] = []
    public internal(set) var pending: [JamMember] = []
    public internal(set) var away: [JamMember] = []
    public internal(set) var permissions: JamPermissions = []
    public internal(set) var locked = false
    public internal(set) var invite: JamInvite?
    public internal(set) var pausedHere = false
    public internal(set) var sittingOut = false
    public internal(set) var queue: [JamEntry] = []
    public internal(set) var entryID: UInt32?
    /// Whether the host plays and from where, only for a guest while the music plays on the host alone
    public internal(set) var hostState: JamState?

    // Only this phone's lookups, kept for as long as the songs are in the shared queue
    var tracks: [String: Track] = [:]

    /// The song the host is on
    public var entry: JamEntry? {
        queue.first { $0.entryID == entryID }
    }

    public func thumbnail(for entry: JamEntry) -> String? {
        tracks[entry.songID]?.thumbnail
    }

    mutating func updateQueue(_ entries: [JamEntry]) {
        let ids = Set(entries.map(\.songID))
        tracks = tracks.filter { ids.contains($0.key) }
        queue = entries
    }
}

extension JamEntry {
    /// For artwork and saving, never for playing
    public var songID: String { videoID.isEmpty ? remoteID : videoID }
}

protocol JamConnection: Sendable {
    var updates: AsyncStream<JamEvent> { get }
    var relayNowMs: Int64? { get }
    func start() async
    func end() async
    func approve(_ slot: UInt8) async
    func deny(_ slot: UInt8) async
    func remove(_ slot: UInt8) async
    func lock(_ on: Bool) async
    func send(_ message: JamMessage, to slot: UInt8?) async
}

extension JamSession: JamConnection {}

/// Keep approvals and removals in the same order as the messages they authorise
@MainActor final class JamLink {
    typealias Command = @Sendable (any JamConnection) async -> Void
    let session: any JamConnection
    let outbound: AsyncStream<Command>.Continuation
    private let writer: Task<Void, Never>
    private var ended = false
    var listening: Task<Void, Never>?
    var room = JamRoom()
    var requiresLocalResume = false
    var applyingGuestControl = false
    let publishing = Debounce(after: .milliseconds(50))
    var lookups: [UInt8: Task<Void, Never>] = [:]
    var additions: [UInt8: [(id: String, next: Bool)]] = [:]

    init(session: any JamConnection) {
        self.session = session
        let (stream, sink) = AsyncStream<Command>.makeStream(bufferingPolicy: .bufferingOldest(64))
        outbound = sink
        writer = Task.detached {
            for await command in stream {
                guard !Task.isCancelled else { break }
                await command(session)
            }
        }
    }

    isolated deinit {
        close()
    }

    func close(in group: DispatchGroup? = nil) {
        guard !ended else { return }
        ended = true
        listening?.cancel()
        publishing.cancel()
        outbound.finish()
        writer.cancel()
        for task in lookups.values { task.cancel() }
        group?.enter()
        Task.detached { [session] in
            await session.end()
            group?.leave()
        }
    }
}

extension PlayerController {
    public func startJam(name: String) {
        connectJam(JamSession(), hosting: saveJamName(name))
    }

    public func joinJam(_ invite: JamInvite, name: String) {
        connectJam(JamSession(joining: invite, name: saveJamName(name)), hosting: nil)
    }

    private func saveJamName(_ name: String) -> String {
        let safe = JamMember(slot: 0, name: JamInvite.isPrivateText(name) ? "" : name).name
        settings.value.jamName = safe
        return safe
    }

    func connectJam(_ session: any JamConnection, hosting name: String?) {
        guard jamLink == nil, casting == nil, !hasStorySoundtrack else {
            return say(String(localized: "Stop casting or close Replay before joining a Jam"))
        }
        let link = JamLink(session: session)
        jamLink = link
        jam = Jam(isHost: name != nil, awaitingApproval: name == nil, status: .connecting)
        if let name {
            jam?.localSlot = 0
            jam?.members = [JamMember(slot: 0, name: name)]
            jam?.permissions = [.add]
        }
        link.listening = Task { [weak self, weak link] in
            guard !Task.isCancelled else { return }
            await session.start()
            for await event in session.updates {
                guard let self, let link, jamLink === link, !Task.isCancelled else { return }
                handleJam(event, link: link)
            }
            guard let self, let link, jamLink === link else { return }
            leaveJam()
        }
    }

    public func leaveJam(endingIn group: DispatchGroup? = nil) {
        guard let link = jamLink else { return }
        link.close(in: group)
        let active = syncingJam
        let hosting = jam?.isHost == true
        if jamGuest != nil { finishJamGuest() }
        jamLink = nil
        jam = nil
        if active {
            audio.skipSilence = settings.value.skipSilence
            applySpeed()
            if hosting, group == nil { prefetchNext() }
        }
    }

    func commandJam(_ command: @escaping JamLink.Command) {
        guard let link = jamLink else { return }
        if case .dropped = link.outbound.yield(command) { leaveJam() }
    }

    func sendJam(_ message: JamMessage, to slot: UInt8? = nil) {
        commandJam { await $0.send(message, to: slot) }
    }

    private func handleJam(_ event: JamEvent, link: JamLink) {
        switch event {
        case .waiting: jam?.status = .waiting
        case .reconnecting, .hostAway:
            jam?.status = event == .hostAway ? .hostAway : .reconnecting
            waitForJamHost()
        case .closed(let reason):
            leaveJam()
            say(reason.notice)
        case .connected:
            guard jam?.isHost == false else { return }
            jam?.status = .connected
            if jamGuest == nil {
                jam?.awaitingApproval = false
                beginJamGuest()
            } else {
                retrySatOutJamSong()
            }
        case .hostBack:
            jam?.status = .connected
            retrySatOutJamSong()
        case .message(let message, _) where jamGuest != nil:
            receiveJamGuest(message)
        default:
            if jam?.isHost == true { handleJamHost(event, link: link) }
        }
    }

    static func canPlayJamTrack(_ track: Track, id: String, settings: SettingsStore) -> Bool {
        track.id == id && track.seedsRadio && !settings.blocked.has(track)
    }

    static func checkedJamTrack(
        _ videoID: String, cached: Track? = nil, music: any MusicService, settings: SettingsStore
    ) async throws -> Track {
        let candidate: Track? = if let cached { cached } else { try await music.jamTracks(videoIds: [videoID]).first }
        try Task.checkCancellation()
        let unavailable = YTMError(.unavailable, String(localized: "YouTube couldn't find that song."))
        guard let track = candidate, canPlayJamTrack(track, id: videoID, settings: settings) else { throw unavailable }
        if settings.value.blockAI, !track.isVideo, !track.isBy(anyOf: settings.value.sparedArtists) {
            guard try await !music.isAITagged(videoId: videoID) else { throw unavailable }
            try Task.checkCancellation()
        }
        guard !settings.blocked.has(track) else { throw unavailable }
        return track
    }
}

private extension JamClose {
    var notice: String {
        switch self {
        case .ended: String(localized: "The Jam has ended")
        case .hostGone, .expired: String(localized: "The Jam timed out")
        case .removed, .denied, .locked: String(localized: "The host isn’t accepting you into this Jam")
        case .full: String(localized: "This Jam is full")
        case .flooding: String(localized: "Too many Jam requests")
        case .upgradeNeeded: String(localized: "Update Lily to join this Jam")
        case .unavailable, .noSuchRoom: String(localized: "This Jam is unavailable")
        }
    }
}
